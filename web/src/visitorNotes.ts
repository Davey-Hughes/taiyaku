/**
 * What this browser keeps of a demo visitor's unsaved notes goes with the
 * visitor. An ordinary account's stay for its next sign-in here; a visitor's
 * account is deleted, so nobody could ever lay theirs back, and they would
 * stay to be read by whoever uses the browser next.
 */
import type { Me } from './api'
import { forgetUnsaved, takeUnsaved } from './unsavedNotes'

/**
 * Whose notes those are. Kept beside them, since a page loaded once the account
 * is deleted is told only that nobody is signed in.
 */
const VISITOR = 'taiyaku.visitor'

/** The visitor this page is signed in as. */
let here: number | undefined

function marked(): number | undefined {
  try {
    const id = localStorage.getItem(VISITOR)
    return id === null ? undefined : Number(id)
  } catch {
    // A browser that refuses its storage has kept nothing to forget.
    return undefined
  }
}

function forget(id: number): void {
  forgetUnsaved(id)
  // Another tab may be signed in as the next visitor by now.
  if (marked() === id) localStorage.removeItem(VISITOR)
}

/** Take `who` as signed in here, and forget a visitor before them. */
export function signedInAs({ user_id, visitor }: Me): void {
  const before = marked()
  if (before !== undefined && before !== user_id) forget(before)
  here = visitor === true ? user_id : undefined
  takeUnsaved(user_id)
  if (here === undefined) {
    // With another store behind this address, an ordinary account can have the
    // id a visitor had. Under that visitor's mark its notes would go as it
    // signs out.
    if (before === user_id) localStorage.removeItem(VISITOR)
    return
  }
  try {
    localStorage.setItem(VISITOR, String(here))
  } catch {
    // Nor are any notes kept, then.
  }
}

/** Forget the visitor signed in here, or the one an earlier page was. */
export function forgetVisitor(): void {
  const id = here ?? marked()
  here = undefined
  if (id !== undefined) forget(id)
}

/**
 * Call `left` once another tab has forgotten the visitor signed in here, until
 * called off. The browser has one session for all its tabs, so what this one
 * went on to save would go under whoever signs in there next.
 */
export function whenVisitorLeaves(left: () => void): () => void {
  const heard = ({ key, newValue }: StorageEvent) => {
    if (key !== VISITOR || here === undefined) return
    if (newValue !== String(here)) left()
  }
  window.addEventListener('storage', heard)
  return () => window.removeEventListener('storage', heard)
}
