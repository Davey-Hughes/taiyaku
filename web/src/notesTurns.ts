/**
 * The turns a work's notes writes and reads take in this tab, for both
 * readers: writes one at a time, each given up in the end, and none sent for
 * an account that has signed out.
 */
import { OPENING_SAVE_WAIT_MS } from './api'
import { within } from './within'

/**
 * How long a notes request may go unanswered before it is given up, so that
 * one the network holds open, as a half-open connection can, ends its write's
 * turn as a refusal rather than holding the work's later writes and its next
 * read behind it. Long enough not to cut a slow link's round trip short. A
 * write given up may still have landed. The comic reader's next then knows it
 * for its own; the book reader's meets it as another device's, merged and told.
 */
export const NOTES_ANSWER_MS = 15_000

/**
 * Each work's notes writes, one after another (O657): a write sent while
 * another is out carries the validator that write is about to move past, and
 * meets it as another device's. Keyed by work at module level, so that a
 * book closed and opened again reads after the closed one's writes, or at
 * `OPENING_SAVE_WAIT_MS`; only the chain is kept, and dropped once it drains.
 */
const writing = new Map<string, Promise<unknown>>()

/**
 * Which sign-in this tab's notes writes belong to: what a session opened now
 * gives `send` for as long as it lasts. Notes are per account, so a
 * write sent under the next account's session would meet that account's notes
 * as another device's, and lay these over them.
 */
let signedIn = 0

export const signInNow = (): number => signedIn

/**
 * Drop every notes write not yet sent, and every request one still out would
 * make next, as the account signs out (`Gate.tsx`'s `signOut`); a book
 * opened after it reads at once.
 */
export function forgetNotesWrites(): void {
  signedIn += 1
  writing.clear()
}

/**
 * A notes request for a session opened under sign-in `account`: refused
 * unsent once that account has signed out, and given up once
 * `NOTES_ANSWER_MS` has passed with no answer.
 */
export async function send<T>(
  account: number,
  what: string,
  request: (signal: AbortSignal) => Promise<T>,
): Promise<T> {
  if (account !== signedIn) throw new Error(`${what}: signed out`)
  const giveUp = new AbortController()
  const timer = setTimeout(() => {
    giveUp.abort(new Error(`${what}: no answer in ${NOTES_ANSWER_MS / 1000} s`))
  }, NOTES_ANSWER_MS)
  try {
    return await request(giveUp.signal)
  } catch (why) {
    // A browser may reject with its own abort error rather than the reason.
    throw giveUp.signal.aborted ? giveUp.signal.reason : why
  } finally {
    clearTimeout(timer)
  }
}

/**
 * Run `write` once every write already queued for `work` has answered, and at
 * once where none is: the page may be going, and then nothing later runs.
 */
export function inTurn<T>(
  work: string,
  write: () => Promise<T>,
): Promise<T | undefined> {
  const before = writing.get(work)
  // `write` tells the reader of its own failure; one it did not foresee still
  // ends its turn, or every later write for the work would wait on it.
  const turn = (before ? before.then(write) : write()).catch((why: unknown) => {
    console.error(why)
    return undefined
  })
  writing.set(work, turn)
  void turn.then(() => {
    if (writing.get(work) === turn) writing.delete(work)
  })
  return turn
}

/**
 * `read`, once the writes still queued for `work` have answered or at
 * `OPENING_SAVE_WAIT_MS`, as a reader opening waits for progress saves
 * (O427): a write held open must not keep a book opened again from its notes.
 */
export function readInTurn<T>(
  work: string,
  read: () => Promise<T>,
): Promise<T> {
  const before = writing.get(work)
  return before ? within(before, OPENING_SAVE_WAIT_MS).then(read) : read()
}
