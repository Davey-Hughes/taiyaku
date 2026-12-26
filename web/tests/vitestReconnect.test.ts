import { createRequire } from 'node:module'
import { dirname, join } from 'node:path'
import { readFileSync } from 'node:fs'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { mendReconnect } from '../vitestReconnect.ts'

/** The client Vitest serves its test pages, as installed. */
const SHIPPED = readFileSync(
  join(
    dirname(
      createRequire(import.meta.url).resolve('@vitest/browser/package.json'),
    ),
    'dist/client.js',
  ),
  'utf8',
)

/** Every socket the client opened, in order. */
let sockets: Socket[] = []
class Socket extends EventTarget {
  readonly OPEN = 1
  readyState = 0
  constructor() {
    super()
    sockets.push(this)
  }
  opens() {
    this.readyState = 1
    this.dispatchEvent(new Event('open'))
  }
  closes() {
    this.readyState = 3
    this.dispatchEvent(new Event('close'))
  }
}

/** Runs `code` as a test page would, and answers how its connection stands. */
function connect(code: string) {
  const runner = { type: 'tester', sessionId: 's', testerId: 't', config: {} }
  const client = new Function(
    'window',
    'location',
    'BroadcastChannel',
    'WebSocket',
    `${code.replace(/^export \{[^}]*\};?$/m, '')}\nreturn client`,
  )(
    { __vitest_browser_runner__: runner },
    { protocol: 'http:', hostname: 'localhost', port: '1' },
    class {},
    Socket,
  ) as { waitForConnection: () => Promise<void> }
  let stands = 'waiting'
  client.waitForConnection().then(
    () => {
      stands = 'connected'
    },
    (e: Error) => {
      stands = e.message
    },
  )
  return () => stands
}

describe('Vitest’s browser client, whose first connection is lost', () => {
  beforeEach(() => {
    sockets = []
    vi.useFakeTimers()
  })
  afterEach(() => {
    vi.useRealTimers()
  })

  const loseThenConnect = async (code: string) => {
    const stands = connect(code)
    sockets[0].closes()
    await vi.advanceTimersByTimeAsync(2000)
    expect(sockets).toHaveLength(2)
    sockets[1].opens()
    await vi.advanceTimersByTimeAsync(60_000)
    return stands()
  }

  // Once this fails, Vitest has mended it, and the plugin can go.
  it('leaves the page waiting for the lost one, as shipped', async () => {
    expect(await loseThenConnect(SHIPPED)).toBe(
      'Cannot connect to the server in 60 seconds',
    )
  })

  it('tells the page of the next one, as mended', async () => {
    expect(await loseThenConnect(mendReconnect(SHIPPED))).toBe('connected')
  })

  it('tells the page of the third, two lost before it', async () => {
    const stands = connect(mendReconnect(SHIPPED))
    for (const lost of [0, 1]) {
      sockets[lost].closes()
      await vi.advanceTimersByTimeAsync(2000)
    }
    sockets[2].opens()
    await vi.advanceTimersByTimeAsync(0)
    expect(stands()).toBe('connected')
  })

  it('still gives up after 60 s where no connection opens', async () => {
    const stands = connect(mendReconnect(SHIPPED))
    await vi.advanceTimersByTimeAsync(60_000)
    expect(stands()).toBe('Cannot connect to the server in 60 seconds')
  })

  it('refuses a client it does not know', () => {
    expect(() => mendReconnect('const client = 1')).toThrow('has changed')
  })
})
