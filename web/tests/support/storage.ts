/**
 * An in-memory `Storage`, for tests that touch preferences.
 *
 * The `node` project has no DOM and no working store: Node's own
 * `localStorage` reads `undefined` there. The `jsdom` project has jsdom's
 * (`jsdom-storage.ts`), emptied after each test; a test stubs this one in
 * to hold its own copy or to read what was written to it.
 *
 * Stubbed with `vi.stubGlobal('localStorage', fakeStorage())` and cleared with
 * `vi.unstubAllGlobals()`, which is the shape `prefs.test.ts` uses for its own
 * tests with this function, so the two cannot drift.
 */
export function fakeStorage(): Storage {
  const map = new Map<string, string>()
  return {
    get length() {
      return map.size
    },
    clear: () => map.clear(),
    getItem: (k) => map.get(k) ?? null,
    key: (i) => [...map.keys()][i] ?? null,
    removeItem: (k) => {
      map.delete(k)
    },
    setItem: (k, v) => {
      map.set(k, v)
    },
  }
}
