import type { Plugin } from 'vite'

const CLIENT = /\/@vitest\/browser\/dist\/client\.js(?:\?|$)/

/** What `mendReconnect` changes in Vitest 5.1.2's client, each found once. */
const EDITS = [
  [
    `		openPromise = new Promise((resolve, reject) => {`,
    `		let follow;
		openPromise = new Promise((resolve, reject) => {
			follow = (next) => {
				clearTimeout(timeout);
				next.then(resolve, reject);
			};`,
  ],
  [
    `				setTimeout(reconnect, reconnectInterval);`,
    `				setTimeout(() => {
					reconnect();
					follow(openPromise);
				}, reconnectInterval);`,
  ],
] as const

/**
 * Vitest's browser client, with whoever waits for its connection told of the
 * one that replaces a first one lost. As shipped it connects again after 2 s
 * and the page goes on waiting for the lost one, which ends the whole run
 * after 60 s (O1018; docs/ci.md, "A connection lost on macOS").
 */
export function mendReconnect(code: string): string {
  return EDITS.reduce((mended, [shipped, instead]) => {
    if (mended.split(shipped).length !== 2) {
      throw new Error(
        "vitestReconnect.ts: Vitest's browser client has changed. See whether it still loses a reconnect (docs/ci.md, \"A connection lost on macOS\"), and mend it anew or drop this plugin.",
      )
    }
    return mended.replace(shipped, () => instead)
  }, code)
}

/** Serves the test pages Vitest's client as `mendReconnect` leaves it. */
export function vitestReconnect(): Plugin {
  return {
    name: 'taiyaku:vitest-reconnect',
    enforce: 'pre',
    transform: (code, id) => (CLIENT.test(id) ? mendReconnect(code) : null),
  }
}
