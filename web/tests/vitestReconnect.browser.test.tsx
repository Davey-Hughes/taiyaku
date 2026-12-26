import { expect, it } from 'vitest'

// `vitestReconnect.test.ts` holds what the mend does to the client; this, that
// Vite serves this very page the mended one.
it('is what this page loaded as Vitest’s client', async () => {
  const clients = performance
    .getEntriesByType('resource')
    .map((entry) => entry.name)
    .filter((name) => /@vitest\/browser\/dist\/client\.js/.test(name))
  expect(clients).toHaveLength(1)
  const served = await (await fetch(clients[0])).text()
  expect(served).toContain('follow(openPromise)')
})
