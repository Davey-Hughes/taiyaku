/**
 * The pages' reads, kept in this tab's memory: one entry per `GET` address,
 * holding the last good answer, the latest failure, and whether a write has
 * made it stale (spec §3).
 *
 * **A set of reads lands together.** A page names every read it needs as one
 * set; the set's answers are applied when the last of them settles, and each
 * listener is told once, so a page drawn from several reads moves in one step
 * rather than one per answer. A request two sets share is applied by
 * whichever lands first, and one a newer request overtook is not applied.
 *
 * **Only the newest request for an address is kept.** `invalidate` never
 * joins a request that is out, because the one out may predate the write
 * that made the address stale; an answer to any request but the newest is
 * dropped, so an older answer landing late cannot undo a newer one. So
 * `invalidate`'s promise follows the newest: a request of its own that a
 * newer one overtook leaves the answer from before, and the promise waits
 * until the newest request for that address has landed.
 *
 * **A mark can tell no one.** `markStale` marks an entry for a write that no
 * page on screen is to take up: a page drawing it keeps drawing it, and one
 * arriving later waits for a read of its own, as after `invalidate`.
 *
 * **What nothing draws is kept up to a count.** The Library view's addresses
 * carry a library, a series or a query, so a long session would keep one
 * entry per series and search visited. Past `IDLE_KEPT` entries nothing
 * draws, the one drawn least recently goes; its next arrival is a first
 * visit. An entry something draws, one held (`hold`), or one whose request
 * is out, is never dropped: the first is on screen, the second is a hidden
 * page's to draw again, and the third's answer would be lost.
 *
 * No React here: `usePage` subscribes through `useSyncExternalStore` on
 * `subscribe` and `entryOf`, which is why an entry is the same object until
 * something in it changes, and why an answer with the same text as the kept
 * one keeps the kept answer, and the entry too unless it was stale or held
 * a failure.
 */

/** One GET the store keeps: its address, and the client call that reads it. */
export interface Read<T> {
  readonly address: string
  readonly fetch: (isResponseCurrent: () => boolean) => Promise<T>
}

export function read<T>(address: string, fetch: Read<T>['fetch']): Read<T> {
  return { address, fetch }
}

/** What the store holds for one address. The same object until it changes. */
export interface Entry<T> {
  /** The last good answer; `undefined` until one lands. */
  readonly answer: T | undefined
  /** The latest attempt's failure, cleared by the next good answer. */
  readonly failure: unknown
  /**
   * Marked by `invalidate` or `markStale`, and as the last page drawing the
   * address goes when a request out at a `markStale` settled it
   * (`Slot.settledBeforeMark`); cleared when a re-read settles.
   */
  readonly stale: boolean
}

/** Exact entries read for an arrival before its page was shown. */
export type PreparedReads = ReadonlyMap<string, Entry<unknown>>

/** Installs document answers in the new tab's live store before hydration. */
export function seedReads(
  prepared: PreparedReads,
  reads: readonly Read<unknown>[],
): void {
  for (const read of reads) {
    const entry = prepared.get(read.address)
    if (entry === undefined) continue
    const slot = slotOf(read)
    slot.entry = entry
    slot.text = JSON.stringify(entry.answer)
  }
}

/**
 * Replaces `r`'s kept entry with a fresh `answer` and tells its listeners if
 * anything changed, without sending a request. Supersedes any earlier request
 * still out for that address.
 */
export function writeRead<T>(r: Read<T>, answer: T): void {
  const slot = slotOf(r)
  slot.read = r
  slot.newest = undefined
  slot.settledBeforeMark = false
  const text = JSON.stringify(answer)
  const kept = slot.entry
  if (kept !== undefined && slot.text !== undefined && text === slot.text) {
    if (kept.failure !== undefined || kept.stale) {
      slot.entry = { answer: kept.answer, failure: undefined, stale: false }
    }
  } else {
    slot.entry = { answer, failure: undefined, stale: false }
    slot.text = text
  }
  trim()
  tell([r.address])
}

type Outcome =
  | { readonly answered: true; readonly answer: unknown }
  | { readonly answered: false; readonly failure: unknown }

/** One call of an address's client function. */
interface Request {
  readonly address: string
  /** The call's outcome; never rejects, so a set waits on all its members. */
  readonly outcome: Promise<Outcome>
  /**
   * Resolves once a set holding the request has landed and told its
   * listeners, whether the request was applied, overtaken or dropped: what
   * `invalidate` waits on for a request that overtook one of its own.
   */
  readonly landed: Promise<void>
  /** Resolves `landed` after listeners are told or the request is abandoned. */
  readonly markLanded: () => void
  /**
   * Set once its outcome is in the entry. A request two sets share is
   * applied by whichever lands first, and the other must change nothing: a
   * failure applied twice would be a new entry, and a redraw, for nothing.
   */
  applied: boolean
  /**
   * Set by `markStale` on a request out for an address something drew then:
   * its answer is from before the mark. It is applied if the address is
   * drawn when it lands, which answers the reader that sent it, since any
   * reader arriving since has sent a request of its own that overtakes it;
   * it is dropped otherwise. No later read joins it, and the entry it
   * settles is marked stale once nothing draws the address.
   */
  beforeMark: boolean
  /** Pending arrivals using this request; undefined once an ordinary read owns it. */
  arrivals: number | undefined
  /** A drawn reader's pre-mark request displaced by a cancellable arrival. */
  displaced?: { request: Request; outcome?: Outcome }
}

interface Slot {
  /**
   * The `Read` the latest request here was started from: how `readsUnder`
   * hands back, to be read again, an address it knows only as a key of
   * `slots`.
   */
  read: Read<unknown>
  entry: Entry<unknown> | undefined
  /** `JSON.stringify(entry.answer)`: a new answer's text is compared to it. */
  text: string | undefined
  /**
   * The newest request for this address. Only its outcome is kept, and until
   * it is applied a `readSet` joins it rather than sending another, unless
   * it was out at a `markStale`. An abandoned arrival can drop its request.
   */
  newest: Request | undefined
  /** The entry the listeners were last told of. */
  told: Entry<unknown> | undefined
  /**
   * The entry was last settled by a request out at a `markStale`, for the
   * page that drew the address then: once nothing draws it, the entry is
   * marked stale, so a page arriving after waits for a read of its own.
   */
  settledBeforeMark: boolean
}

/** Entries kept that nothing draws, past which the least recently drawn goes. */
export const IDLE_KEPT = 50

/**
 * In the order last drawn, oldest first: a slot is put at the end as its
 * last listener goes, and one never drawn stays where it was first read.
 */
const slots = new Map<string, Slot>()
const preparations = new Set<() => void>()
const listeners = new Map<string, Set<() => void>>()

function slotOf(r: Read<unknown>): Slot {
  let slot = slots.get(r.address)
  if (slot === undefined) {
    slot = {
      read: r,
      entry: undefined,
      text: undefined,
      newest: undefined,
      told: undefined,
      settledBeforeMark: false,
    }
    slots.set(r.address, slot)
  }
  return slot
}

/** Holds per address (`hold`); an address is here only while one holds it. */
const pins = new Map<string, number>()

function drawn(address: string): boolean {
  return (listeners.get(address)?.size ?? 0) > 0
}

/** Outside the bound: drawn, or held. */
function spared(address: string): boolean {
  return drawn(address) || pins.has(address)
}

/**
 * Drops the slots drawn least recently until at most `IDLE_KEPT` that nothing
 * draws remain. A drawn or held slot is neither dropped nor counted; one
 * whose newest request is not yet applied is counted but kept, since
 * dropping it would drop the answer its reader waits for.
 */
function trim(): void {
  let idle = 0
  for (const address of slots.keys()) if (!spared(address)) idle += 1
  for (const [address, slot] of slots) {
    if (idle <= IDLE_KEPT) return
    const out = slot.newest !== undefined && !slot.newest.applied
    if (spared(address) || out) continue
    slots.delete(address)
    idle -= 1
  }
}

let trimDue = false

/**
 * `trim` once the work running now is done, after unsubscribe or cancellation.
 * React runs a commit's effect cleanups before its mount effects, so a page
 * leaving lets go of its addresses before the page arriving, drawn already
 * from what is kept, subscribes to its own: trimming at once could drop the
 * entry the arriving page has just drawn.
 */
function trimSoon(): void {
  if (trimDue) return
  trimDue = true
  queueMicrotask(() => {
    trimDue = false
    trim()
  })
}

/**
 * Marks the slot's entry stale and tells no one. A new object only where it
 * was not stale already, so a second mark draws nothing again.
 */
function markEntry(slot: Slot | undefined): void {
  const entry = slot?.entry
  if (slot === undefined || entry === undefined || entry.stale) return
  slot.entry = { ...entry, stale: true }
}

/** Calls the client function now, as the newest request for its address. */
function start(r: Read<unknown>, arriving = false): Request {
  const slot = slotOf(r)
  let request: Request | undefined
  // A shared request is still owned until its last arrival leaves, and
  // clearing the store ends ownership even if a new session reads this address.
  const isResponseCurrent = () =>
    slots.get(r.address) === slot && request?.arrivals !== 0
  // The executor runs before this returns, so the call is sent at once, and
  // a client that throws rather than rejecting fails like any other.
  const call = new Promise<unknown>((resolve) =>
    resolve(r.fetch(isResponseCurrent)),
  )
  let markLanded = (): void => undefined
  const landed = new Promise<void>((resolve) => {
    markLanded = () => resolve()
  })
  request = {
    address: r.address,
    outcome: call.then(
      (answer): Outcome => ({ answered: true, answer }),
      (failure: unknown): Outcome => ({ answered: false, failure }),
    ),
    landed,
    markLanded,
    applied: false,
    beforeMark: false,
    arrivals: arriving ? 1 : undefined,
  }
  slot.read = r
  slot.newest = request
  return request
}

function joinOrStart(r: Read<unknown>, arriving: boolean): Request {
  const out = slots.get(r.address)?.newest
  if (out === undefined || out.applied || out.beforeMark) {
    const request = start(r, arriving)
    if (arriving && out?.beforeMark && !out.applied && drawn(r.address)) {
      request.displaced =
        out.arrivals === undefined ? { request: out } : out.displaced
    }
    return request
  }
  if (!arriving) {
    out.arrivals = undefined
    out.displaced = undefined
  } else if (out.arrivals !== undefined) {
    out.arrivals += 1
  }
  return out
}

/** Drops a request only when the last arrival leaves it without a reader. */
function leaveArrival(requests: readonly Request[]): void {
  const restored: string[] = []
  for (const request of requests) {
    if (request.arrivals === undefined) continue
    request.arrivals -= 1
    if (request.arrivals !== 0 || request.applied) continue
    const slot = slots.get(request.address)
    if (slot?.newest === request) {
      const previous = drawn(request.address) ? request.displaced : undefined
      slot.newest = previous?.request
      if (previous?.outcome !== undefined) {
        apply(previous.request, previous.outcome)
        restored.push(request.address)
      }
    }
    request.markLanded()
  }
  tell(restored)
}

/** Puts a settled request's outcome in its entry, if it is still the newest. */
function apply(request: Request, outcome: Outcome): void {
  const slot = slots.get(request.address)
  // No slot: emptied since the request started. Another newest: overtaken.
  if (slot?.newest !== request) {
    const displaced = slot?.newest?.displaced
    if (displaced?.request === request) displaced.outcome = outcome
    return
  }
  if (request.applied) return
  if (request.beforeMark && !drawn(request.address)) {
    slot.newest = undefined
    return
  }
  request.applied = true
  request.displaced = undefined
  slot.settledBeforeMark = request.beforeMark
  const kept = slot.entry
  if (!outcome.answered) {
    slot.entry = {
      answer: kept?.answer,
      failure: outcome.failure,
      stale: false,
    }
    return
  }
  const text = JSON.stringify(outcome.answer)
  if (kept !== undefined && slot.text !== undefined && text === slot.text) {
    if (kept.failure !== undefined || kept.stale) {
      slot.entry = { answer: kept.answer, failure: undefined, stale: false }
    }
    return
  }
  slot.entry = { answer: outcome.answer, failure: undefined, stale: false }
  slot.text = text
}

/** Calls each listener of `addresses` once, however many of them it is on. */
function notify(addresses: Iterable<string>): void {
  const due = new Set<() => void>()
  for (const address of addresses) {
    for (const listener of listeners.get(address) ?? []) due.add(listener)
  }
  for (const listener of due) listener()
}

/**
 * Tells the listeners of each address whose entry has changed since they
 * were last told of it.
 */
function tell(addresses: Iterable<string>): void {
  const changed: string[] = []
  for (const address of addresses) {
    const slot = slots.get(address)
    if (slot === undefined || slot.entry === slot.told) continue
    slot.told = slot.entry
    changed.push(address)
  }
  notify(changed)
}

interface ReadCancellation {
  readonly stopped: Promise<undefined>
  cancelled: boolean
}

/** Waits for every request, then applies them all and tells once (§3.8). */
async function land(
  requests: readonly Request[],
  addresses: Iterable<string>,
  cancellation?: ReadCancellation,
): Promise<void> {
  const pending = Promise.all(requests.map((q) => q.outcome))
  const outcomes = await (cancellation === undefined
    ? pending
    : Promise.race([pending, cancellation.stopped]))
  if (outcomes === undefined || cancellation?.cancelled) return
  requests.forEach((q, i) => {
    apply(q, outcomes[i])
  })
  trim()
  tell(addresses)
  for (const q of requests) q.markLanded()
}

/**
 * Follows `request`, once it has landed, to the newest request for its
 * address: one a newer request overtook was not applied, so its entry holds
 * the answer from before until the newest lands, and a newer one may
 * overtake that in turn. Ends at a request that was applied, at none out, or
 * at a step that finds `slot`, the one `request` was sent for, emptied: the
 * check is made between steps, so a slot emptied while a newer request is
 * awaited still waits for that request to land.
 */
async function newestLanded(request: Request, slot: Slot | undefined) {
  let followed = request
  while (!followed.applied && slots.get(request.address) === slot) {
    const newest = slot?.newest
    if (newest === undefined || newest === followed) return
    await newest.landed
    followed = newest
  }
}

export function entryOf<T>(r: Read<T>): Entry<T> | undefined {
  return slots.get(r.address)?.entry as Entry<T> | undefined
}

/**
 * Per address; the count of listeners is what "drawn" means to
 * `invalidate`, `markStale` and the bound. The last to go makes its entry the
 * one drawn most recently, and marks it stale if a request out at a
 * `markStale` settled it (`Slot.settledBeforeMark`).
 */
export function subscribe(address: string, listener: () => void): () => void {
  let set = listeners.get(address)
  if (set === undefined) {
    set = new Set()
    listeners.set(address, set)
  }
  set.add(listener)
  return () => {
    set.delete(listener)
    // An unsubscribe called again after its set was let go finds a later
    // listener's set, or none, and must not take that one away.
    if (set.size > 0 || listeners.get(address) !== set) return
    listeners.delete(address)
    const slot = slots.get(address)
    if (slot === undefined) return
    slots.delete(address)
    slots.set(address, slot)
    if (slot.entry !== undefined && slot.settledBeforeMark) {
      slot.settledBeforeMark = false
      markEntry(slot)
    }
    trimSoon()
  }
}

/**
 * The addresses something draws now: a page about to be hidden holds them
 * while its subscriptions still name them. `listeners` keeps an address
 * only while it has a listener.
 */
export function drawnAddresses(): string[] {
  return [...listeners.keys()]
}

/**
 * Keeps each of `addresses` past the idle bound until the answer is called,
 * for a page kept hidden under a reader: its effects are cleaned up, so it
 * listens to nothing, yet it draws these entries again when shown, and one
 * dropped would leave it ready with no answer to draw. A hold is not a
 * listener: `invalidate` and `markStale` mark a held address and read it
 * for no one, since the page shown again reads every address anyway.
 * Holds are counted per address: one held twice is kept until both let go.
 */
export function hold(addresses: Iterable<string>): () => void {
  const held = new Set(addresses)
  for (const address of held) pins.set(address, (pins.get(address) ?? 0) + 1)
  let released = false
  // Lets go once, however often it is called, and does not trim: React runs
  // a commit's passive cleanups before its mount effects, so the page shown
  // again subscribes just after its hold lets go, and trimming here could
  // drop an entry it is drawing. The next landing trims.
  return () => {
    if (released) return
    released = true
    for (const address of held) {
      const left = (pins.get(address) ?? 0) - 1
      if (left > 0) pins.set(address, left)
      else pins.delete(address)
    }
  }
}

/**
 * How many addresses have a slot, a listener, and a hold: exported for its
 * tests.
 */
export function heldCounts(): {
  slots: number
  listened: number
  pinned: number
} {
  return { slots: slots.size, listened: listeners.size, pinned: pins.size }
}

/**
 * Reads `reads` as one set (§3.8): joins the newest request for an address
 * while it is out, starts one otherwise; resolves once the set is applied.
 */
export function readSet(reads: readonly Read<unknown>[]): Promise<void> {
  const requests = reads.map((r) => joinOrStart(r, false))
  return land(
    requests,
    requests.map((q) => q.address),
  )
}

/**
 * Reads an impending page's set without showing it. An invalidation can
 * overtake a request for a page that is not yet drawn; stay with the read
 * until each address has a fresh outcome. Cancellation or a store reset
 * ends the arrival without waiting for its outstanding requests.
 */
export function prepareReads(
  reads: readonly Read<unknown>[],
  wanted: () => boolean,
): { entries: Promise<PreparedReads | undefined>; cancel: () => void } {
  const addresses = reads.map((r) => r.address)
  const release = hold(addresses)
  let stop = () => {}
  const cancellation: ReadCancellation = {
    stopped: new Promise((resolve) => {
      stop = () => resolve(undefined)
    }),
    cancelled: false,
  }
  let requests: Request[] = []
  const cancel = () => {
    if (!preparations.delete(cancel)) return
    cancellation.cancelled = true
    leaveArrival(requests)
    requests = []
    release()
    stop()
    trimSoon()
  }
  preparations.add(cancel)

  async function prepare(): Promise<PreparedReads | undefined> {
    try {
      while (!cancellation.cancelled && wanted()) {
        requests = reads.map((r) => joinOrStart(r, true))
        await land(requests, addresses, cancellation)
        leaveArrival(requests)
        requests = []
        if (cancellation.cancelled || !wanted()) return undefined
        const entries = new Map<string, Entry<unknown>>()
        for (const read of reads) {
          const entry = entryOf(read)
          if (entry === undefined || entry.stale) break
          entries.set(read.address, entry)
        }
        if (reads.every((read) => entries.has(read.address))) return entries
      }
    } finally {
      preparations.delete(cancel)
      leaveArrival(requests)
      release()
      stop()
    }
  }
  return { entries: prepare(), cancel }
}

/**
 * Marks each stale and reads the drawn ones now as one set, always with new
 * requests (§3.2, §3.6). Resolves once each address it sent a request for
 * holds the newest request's outcome: the set applied, and any request that
 * overtook one of its own landed (`newestLanded`). Never rejects.
 */
export function invalidate(...reads: readonly Read<unknown>[]): Promise<void> {
  const named = new Map(reads.map((r) => [r.address, r]))
  const requests: Request[] = []
  for (const [address, r] of named) {
    const slot = slots.get(address)
    // Marked without telling anyone: a page already drawing the answer keeps
    // drawing it until the re-read lands (§4.3), and hears of both at once
    // unless a newer request overtakes the re-read.
    markEntry(slot)
    if (drawn(address)) {
      requests.push(start(r))
    } else if (slot !== undefined) {
      // Not read until something asks for it. A request out for it may
      // predate the write, so it is overtaken: neither joined nor kept.
      slot.newest = undefined
    }
  }
  // Each request's slot, taken as it is sent: one emptied before the set
  // lands ends the wait, rather than leading it into a slot made since.
  const sentTo = requests.map((q) => slots.get(q.address))
  return land(requests, named.keys()).then(async () => {
    await Promise.all(requests.map((q, i) => newestLanded(q, sentTo[i])))
  })
}

/** Whether `address` is `prefix`, or continues it with a query or a path. */
function under(address: string, prefix: string): boolean {
  return (
    address === prefix ||
    address.startsWith(`${prefix}?`) ||
    address.startsWith(`${prefix}/`)
  )
}

/**
 * Every kept address equal to a prefix or continuing it with `?` or `/`, as
 * the `Read` it was last read from: for a write that changes addresses
 * carrying ids and queries it cannot name one by one, so that they can be
 * handed to `invalidate` in one set with reads named outright.
 * `/api/library/series` covers `?library=2` and `/17`, not
 * `/api/library/seriesX`. An address never read, or dropped by the bound, is
 * not here: its next arrival reads it anyway.
 */
export function readsUnder(...prefixes: readonly string[]): Read<unknown>[] {
  return [...slots]
    .filter(([address]) => prefixes.some((p) => under(address, p)))
    .map(([, slot]) => slot.read)
}

/** `invalidate` of `readsUnder(...prefixes)`, resolving as it does. */
export function invalidatePrefix(
  ...prefixes: readonly string[]
): Promise<void> {
  return invalidate(...readsUnder(...prefixes))
}

/**
 * Marks each stale and tells no one, for a write whose change no reader on
 * screen is to take up: a page drawing the answer keeps drawing it, and no
 * request is sent, while a page that arrives later waits for its own read
 * rather than draw what was kept from before the write (§9's call 9). An
 * address with nothing kept has no entry to mark, as a first visit reads it
 * anyway.
 *
 * A request out for an address nothing draws is dropped, as `invalidate`
 * drops it, so its answer from before the mark never lands. One out for an
 * address drawn is the drawing page's read, which may be the one its body
 * waits on, so it still answers that page, not stale, since a waiting page
 * draws no stale entry. No later read joins it, it is dropped if the page
 * has gone when it lands, and the entry it settles is marked stale again
 * once nothing draws the address, so a page arriving after the drawing one
 * has gone waits for a read of its own. A page arriving while it still draws
 * the address would draw that answer at once.
 */
export function markStale(...reads: readonly Read<unknown>[]): void {
  for (const r of reads) {
    const slot = slots.get(r.address)
    if (slot === undefined) continue
    markEntry(slot)
    const out = slot.newest
    if (out === undefined || out.applied) continue
    if (drawn(r.address)) out.beforeMark = true
    else slot.newest = undefined
  }
}

/**
 * A poll's read: a new request applied alone; resolves with its answer,
 * rejects with its failure.
 */
export async function readNow<T>(r: Read<T>): Promise<T> {
  const request = start(r)
  const outcome = await request.outcome
  apply(request, outcome)
  trim()
  tell([r.address])
  request.markLanded()
  if (!outcome.answered) throw outcome.failure
  return outcome.answer as T
}

/**
 * Signing in or out, and every test's end: drops every entry, and every
 * answer still in flight. Cancels prepared arrivals. Other holds stay with
 * their holders: one cleared here would let an older hold's answer take
 * away a newer hold of the same address.
 */
export function emptyReads(): void {
  const held = [...slots]
    .filter(([, slot]) => slot.entry !== undefined)
    .map(([address]) => address)
  // Dropping the slots drops their newest requests too, so an answer to one
  // started before this is overtaken when it lands, and nothing joins it.
  slots.clear()
  for (const cancel of preparations) cancel()
  notify(held)
}
