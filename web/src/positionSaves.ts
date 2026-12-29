/**
 * Checked position saves: refusal classification and per-session known ids.
 *
 * Pure state machine shared by the comic/PDF and EPUB readers (`App.tsx` and
 * `BookReader.tsx`), matching the client rules in
 * `docs/contracts/position-saves.json`.
 */

export type KnewMap = Record<string, string[]>

export interface KnownPosition {
  edition: string
  save?: string
  finished: boolean
}

export interface RefusalCase {
  answer: ReadonlyArray<{
    edition: string
    save: string
    finished: boolean
    onScreen: boolean
  }>
  cleared?: string | null
  save: {
    edition: string
    id: string
    knew: KnewMap
    knewClear?: string | null
  }
  laterOwn: readonly string[]
  unconfirmedOwn: KnewMap
  openReader: boolean
  isNewest: boolean
}

export type RefusalAction =
  | { kind: 'ignore' }
  | { kind: 'acceptOnScreen'; edition: string; save: string }
  | { kind: 'offer'; edition: string; save: string }
  | { kind: 'resend'; dropEditions: string[] }
  | { kind: 'drop' }

export interface PreparedSave {
  readonly id: string
  readonly edition: string
  readonly seq: number
  readonly epoch: number
  readonly turnKnew: KnewMap
  readonly turnKnewClear: string | null
  /** Wire fields to attach to the PUT body; `knew` is omitted on first finish send or old server, `knew_clear` on old server. */
  readonly wire: { save: string; knew?: KnewMap; knew_clear?: string | null }
}

export type SessionConflict<P extends { edition: string; save?: string }> =
  | { kind: 'ignore' }
  | { kind: 'acceptOnScreen'; position: P }
  | { kind: 'offer'; offered: P; answer: readonly P[]; cleared?: string }
  | { kind: 'resend'; isRetry: true }
  | { kind: 'drop' }

const MAX_KNEW = 64

/**
 * Incremented on sign-out and sign-in (`Gate.tsx`) so in-flight saves from a
 * previous account session cannot mutate or show banners under the next.
 */
let accountEpoch = 0

export function forgetPositionSaves(): void {
  accountEpoch += 1
}

/** 16 random bytes as 22-character unpadded base64url (valid 1..64 save id). */
export function randomSaveId(): string {
  const bytes = new Uint8Array(16)
  crypto.getRandomValues(bytes)
  let binary = ''
  for (const byte of bytes) binary += String.fromCharCode(byte)
  return btoa(binary).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '')
}

function cloneKnew(knew: KnewMap): KnewMap {
  const copy: KnewMap = {}
  for (const [edition, ids] of Object.entries(knew)) {
    copy[edition] = [...ids]
  }
  return copy
}

function pushId(map: KnewMap, edition: string, id: string): void {
  const list = map[edition]
  if (list) {
    list.push(id)
  } else {
    map[edition] = [id]
  }
}

export function classifyRefusal(input: RefusalCase): RefusalAction {
  const { answer, save, laterOwn, unconfirmedOwn, openReader, isNewest } = input
  const laterOwnSet = new Set(laterOwn)
  const thisPos = answer.find((p) => p.edition === save.edition)
  const newest = answer[0]

  // Row 1: the answer holds a later save of this device.
  if (answer.some((p) => laterOwnSet.has(p.save))) {
    return { kind: 'ignore' }
  }

  const cleared = input.cleared ?? null
  const knewClear = save.knewClear ?? null
  const clearUnknown = cleared !== null && cleared !== knewClear

  // Row 2: a waiting turn or offline finish never undoes an unknown mark-as-unread.
  if (clearUnknown && !openReader) {
    return { kind: 'drop' }
  }

  const isKnown = (edition: string, id: string): boolean =>
    id === save.id || (save.knew[edition]?.includes(id) ?? false)

  const thisUnknown =
    thisPos !== undefined && !isKnown(thisPos.edition, thisPos.save)
  const newestUnknownOther =
    newest !== undefined &&
    newest.edition !== save.edition &&
    !isKnown(newest.edition, newest.save)

  // Row 3: another device's place in this edition is already on screen,
  // provided newest is not an unknown position in another edition (Row 4).
  if (thisUnknown && thisPos.onScreen && !newestUnknownOther) {
    return {
      kind: 'acceptOnScreen',
      edition: thisPos.edition,
      save: thisPos.save,
    }
  }

  // Row 4: unknown newest position in another edition, or another device's place here.
  if (newestUnknownOther) {
    return { kind: 'offer', edition: newest.edition, save: newest.save }
  }
  if (thisUnknown) {
    return { kind: 'offer', edition: thisPos.edition, save: thisPos.save }
  }

  const goneEditions =
    answer.length === 0
      ? Object.entries(save.knew)
          .filter(([, ids]) => ids.length > 0)
          .map(([edition]) => edition)
      : thisPos === undefined && (save.knew[save.edition]?.length ?? 0) > 0
        ? [save.edition]
        : []

  // Row 5: open reader learns an unknown clear and resends when still newest.
  if (clearUnknown) {
    return isNewest
      ? { kind: 'resend', dropEditions: goneEditions }
      : { kind: 'drop' }
  }

  // Row 6: cleared in this edition or everywhere (server omits known ids).
  if (goneEditions.length > 0) {
    const allGoneUnconfirmedOwn = goneEditions.every((ed) =>
      save.knew[ed].every((id) => unconfirmedOwn[ed]?.includes(id) === true),
    )
    if ((openReader || allGoneUnconfirmedOwn) && isNewest) {
      return { kind: 'resend', dropEditions: goneEditions }
    }
    return { kind: 'drop' }
  }

  // Row 7: overtaken by another device's save or mark.
  return isNewest ? { kind: 'resend', dropEditions: [] } : { kind: 'drop' }
}

interface UnconfirmedSave {
  edition: string
  id: string
  seq: number
}

export class PositionSaveSession {
  private readonly epoch: number
  private disposed = false
  private oldServer = false
  private seq = 0
  private offerSeq = 0
  private confirmed = new Map<string, string>()
  private confirmedSeq = new Map<string, number>()
  private knownClear: string | null = null
  private knownClearSeq = 0
  private unconfirmed: UnconfirmedSave[] = []
  private ownSaves = new Map<string, number>()

  constructor() {
    this.epoch = accountEpoch
  }

  get active(): boolean {
    return !this.disposed && this.epoch === accountEpoch
  }

  dispose(): void {
    this.disposed = true
  }

  /**
   * Take what the server held as the reader opened. `atIndex` is for a reader
   * opened at one of the places: that one and the older are known, and of the
   * newer only those `isOnScreen` says are drawn beside it.
   */
  seed<P extends { edition: string; save?: string }>(
    positions: readonly P[],
    shown:
      | { kind: 'atIndex'; index: number; isOnScreen?: (p: P) => boolean }
      | { kind: 'onScreenOnly'; isOnScreen: (p: P) => boolean }
      | { kind: 'none' },
    cleared?: string,
  ): void {
    if (positions.some((p) => !p.save)) {
      this.oldServer = true
    }
    this.knownClear = cleared ?? null
    this.knownClearSeq = 0
    this.confirmed.clear()
    this.confirmedSeq.clear()
    let known: readonly P[]
    switch (shown.kind) {
      case 'none':
        known = []
        break
      case 'atIndex':
        known = positions.filter(
          (p, i) => i >= shown.index || shown.isOnScreen?.(p),
        )
        break
      case 'onScreenOnly':
        known = positions.filter(shown.isOnScreen)
        break
    }
    for (const p of known) {
      if (p.save) {
        this.confirmed.set(p.edition, p.save)
        this.confirmedSeq.set(p.edition, 0)
      }
    }
  }

  beginSave(
    edition: string,
    opts?: { isFinish?: boolean; isRetry?: boolean; reuseId?: string },
  ): PreparedSave {
    const id = opts?.reuseId ?? randomSaveId()
    this.seq += 1
    const seq = this.seq
    const turnKnew = this.buildTurnKnew(opts?.reuseId)
    const turnKnewClear = this.knownClear
    if (this.active) {
      this.ownSaves.set(id, seq)
      this.unconfirmed = this.unconfirmed.filter((u) => u.id !== id)
      this.unconfirmed.push({ edition, id, seq })
    }
    const includeKnew =
      !this.oldServer && !(opts?.isFinish === true && opts?.isRetry !== true)
    const wire: { save: string; knew?: KnewMap; knew_clear?: string | null } =
      this.oldServer
        ? { save: id }
        : includeKnew
          ? { save: id, knew: cloneKnew(turnKnew), knew_clear: turnKnewClear }
          : { save: id, knew_clear: turnKnewClear }
    return {
      id,
      edition,
      seq,
      epoch: this.epoch,
      turnKnew,
      turnKnewClear,
      wire,
    }
  }

  onSaved(prepared: PreparedSave): void {
    if (!this.active || prepared.epoch !== this.epoch) return
    if ((this.confirmedSeq.get(prepared.edition) ?? 0) < prepared.seq) {
      this.confirmed.set(prepared.edition, prepared.id)
      this.confirmedSeq.set(prepared.edition, prepared.seq)
    }
    this.unconfirmed = this.unconfirmed.filter(
      (u) => !(u.edition === prepared.edition && u.seq <= prepared.seq),
    )
  }

  onError(prepared: PreparedSave): void {
    if (!this.active || prepared.epoch !== this.epoch) return
  }

  onConflict<P extends { edition: string; save?: string; end?: unknown }>(
    prepared: PreparedSave,
    answer: readonly P[],
    isOnScreen: (p: P) => boolean,
    cleared?: string,
  ): SessionConflict<P> {
    if (!this.active || prepared.epoch !== this.epoch) {
      return { kind: 'ignore' }
    }
    const laterOwn: string[] = []
    for (const [id, seq] of this.ownSaves) {
      if (seq > prepared.seq) laterOwn.push(id)
    }
    const unconfirmedOwn: KnewMap = {}
    for (const u of this.unconfirmed) {
      if (u.id !== prepared.id) {
        pushId(unconfirmedOwn, u.edition, u.id)
      }
    }
    const action = classifyRefusal({
      answer: answer.map((p) => ({
        edition: p.edition,
        save: p.save ?? '',
        finished: p.end !== undefined,
        onScreen: isOnScreen(p),
      })),
      cleared: cleared ?? null,
      save: {
        edition: prepared.edition,
        id: prepared.id,
        knew: prepared.turnKnew,
        knewClear: prepared.turnKnewClear,
      },
      laterOwn,
      unconfirmedOwn,
      openReader: true,
      isNewest: prepared.seq === this.seq,
    })
    // A 409 means this save was not stored; drop it so retries do not list a refused id.
    this.unconfirmed = this.unconfirmed.filter((u) => u.id !== prepared.id)

    switch (action.kind) {
      case 'ignore':
        return { kind: 'ignore' }
      case 'acceptOnScreen': {
        this.recordKnownClear(cleared, prepared.seq)
        const position = answer.find((p) => p.edition === action.edition)!
        if (position.save) {
          this.recordKnown(position.edition, position.save, prepared.seq)
        }
        return { kind: 'acceptOnScreen', position }
      }
      case 'offer': {
        const offered = answer.find((p) => p.edition === action.edition)!
        this.offerSeq = prepared.seq
        return cleared !== undefined
          ? { kind: 'offer', offered, answer, cleared }
          : { kind: 'offer', offered, answer }
      }
      case 'resend': {
        this.recordKnownClear(cleared, prepared.seq)
        for (const edition of action.dropEditions) {
          this.confirmed.delete(edition)
          this.confirmedSeq.delete(edition)
          this.unconfirmed = this.unconfirmed.filter(
            (u) => u.edition !== edition,
          )
        }
        return { kind: 'resend', isRetry: true }
      }
      case 'drop':
        this.recordKnownClear(cleared, prepared.seq)
        return { kind: 'drop' }
    }
  }

  markOfferDrawn<P extends { edition: string; save?: string }>(
    offered: P,
    answer: readonly P[],
    refusedEdition: string,
    cleared?: string,
  ): void {
    if (!this.active) return
    const seqFloor = this.offerSeq
    this.recordKnownClear(cleared, seqFloor)
    const start = answer.findIndex(
      (p) =>
        p === offered ||
        (p.edition === offered.edition && p.save === offered.save),
    )
    const known = start >= 0 ? answer.slice(start) : [offered]
    for (const p of known) {
      if (p.save) this.recordKnown(p.edition, p.save, seqFloor)
    }
    if (!answer.some((p) => p.edition === refusedEdition)) {
      if ((this.confirmedSeq.get(refusedEdition) ?? 0) <= seqFloor) {
        this.confirmed.delete(refusedEdition)
        this.confirmedSeq.delete(refusedEdition)
      }
      this.unconfirmed = this.unconfirmed.filter(
        (u) => !(u.edition === refusedEdition && u.seq <= seqFloor),
      )
    }
  }

  private recordKnownClear(
    cleared: string | undefined,
    seqFloor: number,
  ): void {
    if (cleared !== undefined && this.knownClearSeq <= seqFloor) {
      this.knownClear = cleared
      this.knownClearSeq = seqFloor
    }
  }

  private recordKnown(edition: string, saveId: string, seqFloor: number): void {
    if ((this.confirmedSeq.get(edition) ?? 0) <= seqFloor) {
      this.confirmed.set(edition, saveId)
      this.confirmedSeq.set(edition, seqFloor)
    }
    this.unconfirmed = this.unconfirmed.filter(
      (u) => !(u.edition === edition && u.seq <= seqFloor),
    )
  }

  private buildTurnKnew(excludeId?: string): KnewMap {
    const knew: KnewMap = {}
    let count = 0
    for (const [edition, id] of this.confirmed) {
      if (count >= MAX_KNEW) break
      pushId(knew, edition, id)
      count += 1
    }
    const remaining = MAX_KNEW - count
    if (remaining > 0) {
      const pending = this.unconfirmed.filter(
        (u) => u.id !== excludeId && knew[u.edition]?.includes(u.id) !== true,
      )
      for (const u of pending.slice(-remaining)) {
        pushId(knew, u.edition, u.id)
      }
    }
    return knew
  }
}
