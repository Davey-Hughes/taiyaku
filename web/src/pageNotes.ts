/**
 * One work's notes as the comic reader holds them, from the read to the last
 * write's answer. A class outside React, set as a read, a change or an answer
 * comes: a write that fires between an answer and the render after it would
 * otherwise send the notes from before that answer against its validator.
 */
import type { FetchedNotes } from './api'
import {
  current,
  emptyHistory,
  type History,
  record,
  stepHistory,
} from './history'
import { type Asked, KeptNotes, type Laid } from './keptNotes'
import {
  afterAnswer,
  type Draft,
  editsToWrite,
  isBlank,
  mergeSince,
  type Note,
  type NotesDoc,
  sameNotes,
  stepOver,
  withoutNote,
} from './notes'
import { inTurn, send, signInNow } from './notesTurns'
import { type SaveOutcome, saveNotes, writeGate } from './notesWrite'

/** `api.ts`'s `putNotes` and `getNotes`, each with the signal that gives it up. */
export interface SignalledPorts {
  put(
    work: string,
    etag: string,
    doc: NotesDoc,
    signal: AbortSignal,
  ): Promise<FetchedNotes>
  get(work: string, signal: AbortSignal): Promise<FetchedNotes>
}

export class PageNotes {
  readonly work: string
  /**
   * The notes as last read, sent or answered, which the page draws the
   * session's edits over. As sent and not only as stored, or a note whose
   * write was refused would leave the page as its editor closes, and the next
   * write would go without it.
   */
  drawn: Note[] = []
  /**
   * Each state written here, and the one in force. Recorded as its write is
   * asked for: an answer can come after a step back, and would put the state
   * stepped back from on top again.
   */
  history: History<Note[]> = emptyHistory<Note[]>([])
  private readonly kept: KeptNotes
  /** The notes the server is known to hold, and their validator. */
  private stored: NotesDoc | undefined
  private etag: string | undefined
  /** The notes with every change made here: what the next write sends. */
  private mine: Note[] = []
  /**
   * The write waiting its turn, which will send whatever `mine` then is, and
   * whom to tell as it goes.
   */
  private waiting:
    | { turn: Promise<SaveOutcome | undefined>; started: (() => void)[] }
    | undefined
  /** What the last write to be answered sent, and the notes it came back with. */
  private answered: { sent: Note[]; notes: Note[] } | undefined
  /** The sign-in it was opened under. */
  private readonly signedIn = signInNow()

  constructor(work: string, account: number | undefined) {
    this.work = work
    this.kept = new KeptNotes(work, account)
  }

  /** Answer the browser's other tabs for what is kept here, until called off. */
  hold(): () => void {
    return this.kept.hold()
  }

  /** What `read` waits for, asked as the notes are read. */
  ask(): Promise<Asked> | undefined {
    return this.kept.ask()
  }

  /** Take the notes as just read, with what this browser had kept laid over them. */
  read(doc: NotesDoc, etag: string | undefined, asked?: Asked): Laid {
    this.stored = doc
    this.etag = etag
    const laid = this.kept.lay(doc.notes, etag, asked)
    this.drawn = laid.notes
    this.mine = laid.notes
    // What was laid back is a step, so that it can be undone.
    this.history = record(emptyHistory(doc.notes), laid.notes, sameNotes)
    return laid
  }

  /** Take the session's `edits`, each time one changes. */
  edit(edits: Record<string, Note>): void {
    this.mine = this.withEdits(edits)
    this.keep()
  }

  /** The editing session as the last answer leaves it (`afterAnswer`). */
  settled(draft: Draft): Draft {
    if (!this.answered) return draft
    return afterAnswer(draft, this.answered.sent, this.answered.notes)
  }

  /** Take the session's `edits` with the note `id` deleted. */
  remove(id: string, edits: Record<string, Note>): void {
    this.replace(withoutNote(this.withEdits(edits), id))
  }

  /**
   * Step through the history: false where there is nowhere to go. What is not
   * written yet is made a step first, or stepping back would drop it and the
   * step before it.
   */
  step(to: (history: History<Note[]>) => History<Note[]>): boolean {
    const from = record(this.history, this.mine, sameNotes)
    const step = stepHistory(from, to(from))
    if (!step) return false
    this.history = step.history
    this.replace(step.write)
    return true
  }

  /**
   * The notes with `edits` over them, less one the server never had that says
   * and marks nothing: `drawn` holds a note whose write was refused, which
   * `editsToWrite` alone would take for one that exists.
   */
  private withEdits(edits: Record<string, Note>): Note[] {
    const stored = new Set(this.stored?.notes.map(({ id }) => id))
    return editsToWrite(this.drawn, edits).filter(
      (note) => stored.has(note.id) || !isBlank(note),
    )
  }

  /**
   * Take `notes` whole. Drawn from now on: what they leave out is no edit
   * that a later one could be laid over.
   */
  private replace(notes: Note[]): void {
    this.drawn = notes
    this.mine = notes
    this.keep()
  }

  /**
   * Write the notes as they stand when the work's writes before this one have
   * answered. One at a time: a write that met a later one's notes would take
   * them for another device's, and lay its own older words over them.
   * `started` is called as it goes. Undefined where the notes are not read yet.
   */
  write(
    ports: SignalledPorts,
    started?: () => void,
  ): Promise<SaveOutcome | undefined> {
    this.history = record(this.history, this.mine, sameNotes)
    this.mine = current(this.history)
    this.drawn = this.mine
    if (this.waiting) {
      if (started) this.waiting.started.push(started)
      return this.waiting.turn
    }
    const tell = started ? [started] : []
    let waits = true
    const turn = inTurn(this.work, () => {
      waits = false
      this.waiting = undefined
      for (const told of tell) told()
      return this.send(ports)
    })
    if (waits) this.waiting = { turn, started: tell }
    return turn
  }

  private async send(ports: SignalledPorts): Promise<SaveOutcome | undefined> {
    const gate = writeGate(this.stored, this.etag)
    if (gate.kind === 'wait') return undefined
    if (gate.kind === 'refuse') return { kind: 'refused', notice: gate.notice }
    const sent = this.mine
    const before = new Set(this.history.entries)
    const [unanswered, recent] = this.kept.unanswered()
    this.drawn = sent
    const outcome = await saveNotes(
      this.work,
      gate.etag,
      gate.doc,
      sent,
      {
        put: (work, etag, doc) =>
          send(this.signedIn, 'writing notes', (signal) => {
            // Kept with the write before it goes: the page may be left while
            // it is out.
            this.kept.sending(sent, etag)
            this.keep()
            return ports.put(work, etag, doc, signal)
          }),
        get: (work) =>
          send(this.signedIn, 'reading notes', (signal) =>
            ports.get(work, signal),
          ),
      },
      unanswered,
      recent,
    )
    if (outcome.kind === 'refused') return outcome
    const { doc, etag } = outcome
    // What changed while the write was out is laid over its answer, which may
    // hold another device's notes. Each state once, so that the notes and the
    // step they are stay one: laid twice, they can differ in the order of their
    // fields, which the history would take for a further step.
    const laid = new Map([[sent, doc.notes]])
    // The notes as read, or sent before, count as known: a note deleted by
    // `sent` and put back since as it was is no change over another device's
    // words in it.
    const known = [gate.doc.notes, ...unanswered]
    const over = (notes: Note[]): Note[] => {
      const to = laid.get(notes) ?? mergeSince(doc.notes, sent, notes, known)
      laid.set(notes, to)
      return to
    }
    this.drawn = over(this.drawn)
    this.mine = over(this.mine)
    // Every step too: one from before a merge would write the other device's
    // notes away. The one in force, and each made while the write was out, is
    // laid as the notes are, or an undo would take words typed then with it.
    const entries = this.history.entries.map((step) =>
      before.has(step) && !laid.has(step)
        ? stepOver(step, doc.notes, sent)
        : over(step),
    )
    this.history = { ...this.history, entries }
    this.answered = { sent, notes: doc.notes }
    this.stored = doc
    this.etag = etag
    this.kept.sent = []
    this.keep()
    return outcome
  }

  private keep(): void {
    if (this.stored) this.kept.keep(this.stored.notes, this.mine)
  }
}
