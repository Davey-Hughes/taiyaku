import { describe, expect, it } from 'vitest'

describe('the jsdom project’s localStorage', () => {
  it('is the jsdom window’s, and keeps what is written to it', () => {
    const { window } = (globalThis as unknown as { jsdom: { window: Window } })
      .jsdom
    expect(localStorage).toBe(window.localStorage)
    const key = 'jsdom-storage.test'
    expect(localStorage.getItem(key)).toBeNull()
    localStorage.setItem(key, 'kept')
    expect(localStorage.getItem(key)).toBe('kept')
    localStorage.removeItem(key)
    expect(localStorage.getItem(key)).toBeNull()
  })
})

// These two run in order: the second sees the first's write unless the store
// is emptied between tests.
describe('the jsdom project’s localStorage between tests', () => {
  const key = 'jsdom-storage.test.between'

  it('takes a write in one test', () => {
    localStorage.setItem(key, 'left')
    expect(localStorage.getItem(key)).toBe('left')
  })

  it('starts the next test without it', () => {
    expect(localStorage.getItem(key)).toBeNull()
  })
})
