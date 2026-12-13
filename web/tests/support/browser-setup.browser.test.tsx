import { expect, it } from 'vitest'

// The two run in this order: the first leaves the page's session history at
// Chromium's cap, and `browser-setup.ts` has to cut it back to one entry
// before the second (O873).
it('a test can push more entries than the session history keeps', () => {
  for (let i = 0; i < 60; i++) history.pushState(null, '', location.href)
  expect(history.length).toBeGreaterThan(1)
})

it('the next test opens on one history entry, whatever the test before it left', () => {
  expect(history.length).toBe(1)
})
