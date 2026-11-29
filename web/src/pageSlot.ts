/**
 * The page slot's reveals (`keptPage.ts`): a module that imports only React,
 * since the scroll keeper reads them, and the page slot imports the way back
 * (`back.ts`), which imports the scroll keeper.
 */
import { type Context, createContext, useContext, useState } from 'react'

/** How many times the page slot has shown its page again from under a reader; 0 outside a page slot. */
export const Reveals: Context<number> = createContext(0)

/** The page slot's reveal count, which changes each time its page is shown again. */
export function useReveals(): number {
  return useContext(Reveals)
}

/**
 * Calls `reset` when the page slot shows its page again from under a reader.
 * It runs in the render that shows the page, so the commit that unhides it
 * already holds the reset, where an effect would paint a frame of the old
 * state first; `reset` sets this component's state and clears refs
 * idempotently, since a render React throws away runs it again.
 */
export function useOnReveal(reset: () => void): void {
  const reveals = useContext(Reveals)
  const [seen, setSeen] = useState(reveals)
  if (seen !== reveals) {
    setSeen(reveals)
    reset()
  }
}
