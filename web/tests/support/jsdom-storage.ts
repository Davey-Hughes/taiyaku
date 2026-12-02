/**
 * Gives the `jsdom` project jsdom's own `localStorage`, empty at each test.
 *
 * Node defines `localStorage` on the global itself, as a getter that reads
 * `undefined` and warns unless Node is started with `--localstorage-file`.
 * Vitest copies a jsdom window key onto the global only when the global
 * lacks it or the key is on Vitest's own list, which `localStorage` is not,
 * so Node's getter stays and `prefs.ts` reads `undefined`. The
 * window's own store is put in its place as a plain configurable value,
 * set without reading Node's getter, so `vi.stubGlobal` can still swap it.
 *
 * Emptied after each test, so no test starts with a preference an earlier
 * one saved.
 */
import { afterEach } from 'vitest'

const { window } = (globalThis as unknown as { jsdom: { window: Window } })
  .jsdom

Object.defineProperty(globalThis, 'localStorage', {
  configurable: true,
  enumerable: true,
  writable: true,
  value: window.localStorage,
})

afterEach(() => {
  window.localStorage.clear()
})
