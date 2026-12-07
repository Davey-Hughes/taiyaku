import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { Unauthenticated, whenSignedOut } from '../src/api'
import { openBook } from '../src/book'
import {
  bookUrl,
  clearBookPreload,
  leaveBookPreload,
  preloadBook,
  takeBookPreload,
} from '../src/bookPreload'
import { deferred } from './support/async'

const bookBytes = '{\n  "work": "坊っちゃん"\n}\n'
const live = () => true

function bookResponse() {
  return new Response(bookBytes, {
    headers: { 'content-type': 'application/json', etag: '"book"' },
  })
}

function unchanged(tag = '"book"') {
  return new Response(null, { status: 304, headers: { etag: tag } })
}

function stubFetch() {
  const fetch = vi.fn<typeof globalThis.fetch>()
  vi.stubGlobal('fetch', fetch)
  return fetch
}

describe('book preload', () => {
  beforeEach(() => {
    vi.useFakeTimers()
  })

  afterEach(() => {
    clearBookPreload()
    whenSignedOut(() => undefined)
    vi.restoreAllMocks()
    vi.unstubAllGlobals()
    vi.useRealTimers()
  })

  it('deduplicates while pending and ready', async () => {
    const response = deferred<Response>()
    const fetch = stubFetch().mockReturnValue(response.promise)
    const book = bookResponse()
    const blob = vi.spyOn(book, 'blob')
    const json = vi.spyOn(book, 'json')

    expect(bookUrl('a/b 日本')).toBe(
      '/api/works/a%2Fb%20%E6%97%A5%E6%9C%AC/book',
    )
    preloadBook('a/b 日本')
    preloadBook('a/b 日本')
    expect(fetch).toHaveBeenCalledTimes(1)
    expect(fetch).toHaveBeenCalledWith(
      '/api/works/a%2Fb%20%E6%97%A5%E6%9C%AC/book',
      { priority: 'low', signal: expect.any(AbortSignal) },
    )

    response.resolve(book)
    await vi.advanceTimersByTimeAsync(0)
    expect(blob).toHaveBeenCalledTimes(1)
    expect(json).not.toHaveBeenCalled()
    preloadBook('a/b 日本')
    expect(fetch).toHaveBeenCalledTimes(1)
  })

  it('validates as soon as the tag is known and decodes only after a matching 304 and body', async () => {
    const speculative = deferred<Response>()
    const pendingBody = deferred<Blob>()
    const book = bookResponse()
    const bytes = new Blob([bookBytes])
    const decode = vi.spyOn(bytes, 'text')
    vi.spyOn(book, 'blob').mockReturnValue(pendingBody.promise)
    const fetch = stubFetch()
      .mockReturnValueOnce(speculative.promise)
      .mockResolvedValueOnce(unchanged())
    preloadBook('w')
    const opening = openBook('w', () => true)
    expect(fetch).toHaveBeenCalledOnce()

    speculative.resolve(book)
    await vi.advanceTimersByTimeAsync(0)
    expect.soft(fetch).toHaveBeenNthCalledWith(2, '/api/works/w/book', {
      headers: { 'If-None-Match': '"book"' },
      cache: 'no-store',
      signal: expect.any(AbortSignal),
    })
    expect(decode).not.toHaveBeenCalled()

    pendingBody.resolve(bytes)
    await expect(opening).resolves.toEqual({ work: '坊っちゃん' })
    expect(decode).toHaveBeenCalledOnce()
    expect(fetch).toHaveBeenCalledTimes(2)
  })

  it('opens the current account’s narrower representation without waiting for the old body', async () => {
    const oldBytes = new Blob([
      JSON.stringify({ editions: { public: {}, private: {} } }),
    ])
    const old = bookResponse()
    const body = deferred<Blob>()
    vi.spyOn(old, 'blob').mockReturnValue(body.promise)
    const decodeOld = vi.spyOn(oldBytes, 'text')
    const narrower = { editions: { public: {} } }
    let currentAccount = 'A'
    const fetch = stubFetch().mockImplementation(async () =>
      currentAccount === 'A'
        ? old
        : Response.json(narrower, {
            headers: { etag: '"narrower"' },
          }),
    )
    preloadBook('w')
    await vi.advanceTimersByTimeAsync(0)
    currentAccount = 'B'
    const opening = openBook('w', () => true)
    const opened = vi.fn()
    void opening.then(opened, opened)
    await vi.advanceTimersByTimeAsync(0)
    const wasAborted = fetch.mock.calls[0][1]?.signal?.aborted
    expect.soft(opened).toHaveBeenCalledWith(narrower)

    body.resolve(oldBytes)
    await expect(opening).resolves.toEqual(narrower)
    expect(wasAborted).toBe(true)
    expect(decodeOld).not.toHaveBeenCalled()
    expect(fetch).toHaveBeenCalledTimes(2)
  })

  it.each([401, 403, 404, 'offline'] as const)(
    'does not expose a completed speculative body on foreground %s',
    async (refusal) => {
      const book = bookResponse()
      const signedOut = vi.fn()
      whenSignedOut(signedOut)
      const fetch = stubFetch().mockResolvedValueOnce(book)
      if (refusal === 'offline')
        fetch.mockRejectedValueOnce(new TypeError('offline'))
      else
        fetch.mockResolvedValueOnce(
          new Response('refused', { status: refusal }),
        )
      preloadBook('w')
      await vi.advanceTimersByTimeAsync(0)
      expect(book.bodyUsed).toBe(true)

      await expect(openBook('w', () => true)).rejects.toThrow(
        refusal === 401 ? Unauthenticated : String(refusal),
      )
      expect(fetch).toHaveBeenCalledTimes(2)
      expect(signedOut).toHaveBeenCalledTimes(refusal === 401 ? 1 : 0)
    },
  )

  it('does not use the old body if a 304 does not echo its tag', async () => {
    const updated = { title: 'Fresh book' }
    const fetch = stubFetch()
      .mockResolvedValueOnce(bookResponse())
      .mockResolvedValueOnce(unchanged('"different"'))
      .mockResolvedValueOnce(Response.json(updated))
    preloadBook('w')

    await expect(openBook('w', live)).resolves.toEqual(updated)
    expect(fetch.mock.calls[2]).toEqual(['/api/works/w/book'])
    expect(fetch).toHaveBeenCalledTimes(3)
  })

  it('does not use a drain failure to bypass a pending foreground refusal', async () => {
    const validation = deferred<Response>()
    const response = bookResponse()
    const body = deferred<Blob>()
    vi.spyOn(response, 'blob').mockReturnValue(body.promise)
    const fetch = stubFetch()
      .mockResolvedValueOnce(response)
      .mockReturnValueOnce(validation.promise)
    preloadBook('w')
    const opening = openBook('w', live).catch((error: unknown) => error)
    await vi.advanceTimersByTimeAsync(0)
    body.reject(new TypeError('body interrupted'))
    await vi.advanceTimersByTimeAsync(0)

    validation.resolve(new Response('refused', { status: 403 }))
    expect(await opening).toMatchObject({
      message: '/api/works/w/book: 403 refused',
    })
    expect(fetch).toHaveBeenCalledTimes(2)
  })

  it('ignores a late foreground 401 after departure and leaves the new preload takeable', async () => {
    const validation = deferred<Response>()
    const signedOut = vi.fn()
    whenSignedOut(signedOut)
    const fetch = stubFetch()
      .mockResolvedValueOnce(bookResponse())
      .mockReturnValueOnce(validation.promise)
      .mockResolvedValueOnce(bookResponse())
      .mockResolvedValueOnce(unchanged())
    preloadBook('w')
    await vi.advanceTimersByTimeAsync(0)
    let live = true
    const opening = openBook('w', () => live).catch((error: unknown) => error)
    const signal = fetch.mock.calls[1]?.[1]?.signal

    live = false
    leaveBookPreload('w')
    preloadBook('other')
    validation.resolve(new Response(null, { status: 401 }))
    await vi.advanceTimersByTimeAsync(0)

    expect(await opening).toMatchObject({ name: 'AbortError' })
    expect(signal?.aborted).toBe(true)
    expect(signedOut).not.toHaveBeenCalled()
    expect(fetch).toHaveBeenCalledTimes(3)
    await expect(openBook('other', () => true)).resolves.toEqual({
      work: '坊っちゃん',
    })
  })

  it('does not fall back or validate from a delayed tag after the opening has left', async () => {
    const response = deferred<Response>()
    const fetch = stubFetch().mockReturnValueOnce(response.promise)
    preloadBook('w')
    let live = true
    const opening = openBook('w', () => live)
    live = false
    response.resolve(bookResponse())
    await expect(opening).rejects.toMatchObject({ name: 'AbortError' })
    expect(fetch).toHaveBeenCalledOnce()
  })

  it('does not deliver a replacement body decoded after the opening left', async () => {
    const replacement = Response.json({ title: 'Current book' })
    const decoded = deferred<unknown>()
    const parse = vi.spyOn(replacement, 'json').mockReturnValue(decoded.promise)
    const fetch = stubFetch()
      .mockResolvedValueOnce(bookResponse())
      .mockResolvedValueOnce(replacement)
    preloadBook('w')
    let active = true
    const opening = openBook('w', () => active)
    await vi.advanceTimersByTimeAsync(0)
    expect(parse).toHaveBeenCalledOnce()

    active = false
    decoded.resolve({ title: 'Current book' })
    await expect(opening).rejects.toMatchObject({ name: 'AbortError' })
    expect(fetch).toHaveBeenCalledTimes(2)
  })

  it.each(['pending', 'completed'])('takes a %s body once', async (state) => {
    const response = deferred<Response>()
    const fetch = stubFetch()
      .mockReturnValueOnce(response.promise)
      .mockResolvedValueOnce(unchanged())

    preloadBook('w')
    if (state === 'completed') {
      response.resolve(bookResponse())
      await vi.advanceTimersByTimeAsync(0)
    }
    const taken = takeBookPreload('w', live)
    expect(taken).toBeInstanceOf(Promise)
    expect(takeBookPreload('w', live)).toBeUndefined()
    if (state === 'pending') response.resolve(bookResponse())

    const body = await taken
    expect(body).toBeInstanceOf(Blob)
    expect(await body?.text()).toBe(bookBytes)
    expect(takeBookPreload('w', live)).toBeUndefined()
    expect(fetch).toHaveBeenCalledTimes(2)
  })

  it('expires at 30 seconds from dispatch', async () => {
    const response = deferred<Response>()
    const fetch = stubFetch()
      .mockReturnValueOnce(response.promise)
      .mockResolvedValueOnce(bookResponse())
      .mockResolvedValueOnce(unchanged())
    preloadBook('w')
    expect(fetch).toHaveBeenCalledOnce()
    const signal = fetch.mock.calls[0][1]?.signal

    await vi.advanceTimersByTimeAsync(29_999)
    preloadBook('w')
    const taken = takeBookPreload('w', live)
    expect(taken).toBeInstanceOf(Promise)
    expect(signal?.aborted).toBe(false)
    expect(fetch).toHaveBeenCalledTimes(1)

    await vi.advanceTimersByTimeAsync(1)
    expect(signal?.aborted).toBe(true)
    await expect(taken).resolves.toBeUndefined()
    expect(takeBookPreload('w', live)).toBeUndefined()
    preloadBook('w')
    expect(fetch).toHaveBeenCalledTimes(2)
    expect(await (await takeBookPreload('w', live))?.text()).toBe(bookBytes)
  })

  it('cannot take a completed body past its deadline before the timer runs', async () => {
    const book = bookResponse()
    stubFetch().mockResolvedValue(book)
    preloadBook('w')
    await vi.advanceTimersByTimeAsync(0)
    expect(book.bodyUsed).toBe(true)

    vi.setSystemTime(Date.now() + 30_000)
    expect(takeBookPreload('w', live)).toBeUndefined()
  })

  it.each(['fetch fails', 'non-2xx', 'body fails', 'untagged success'])(
    'cannot publish a response when %s',
    async (failure) => {
      const response = deferred<Response>()
      const fetch = stubFetch().mockImplementation(async (_url, init) =>
        init?.cache === 'no-store' ? unchanged() : bookResponse(),
      )
      fetch.mockReturnValueOnce(response.promise)
      preloadBook('w')
      const taken = takeBookPreload('w', live)
      expect(taken).toBeInstanceOf(Promise)

      switch (failure) {
        case 'fetch fails':
          response.reject(new TypeError('failed to fetch'))
          break
        case 'non-2xx':
          response.resolve(new Response('book unavailable', { status: 503 }))
          break
        case 'body fails': {
          const book = bookResponse()
          await book.text()
          response.resolve(book)
          break
        }
        case 'untagged success':
          response.resolve(new Response('{"editions":[]}'))
          break
      }

      await expect(taken).resolves.toBeUndefined()
      expect(takeBookPreload('w', live)).toBeUndefined()
      preloadBook('w')
      expect(await (await takeBookPreload('w', live))?.text()).toBe(bookBytes)
      expect(
        fetch.mock.calls.filter(([, init]) => init?.priority === 'low'),
      ).toHaveLength(2)
    },
  )

  it.each(['clear', 'replacement'])(
    '%s wakes a pending take and its late body cannot clear a replacement',
    async (invalidation) => {
      const stale = bookResponse()
      const staleBody = deferred<Blob>()
      const readStaleBody = vi
        .spyOn(stale, 'blob')
        .mockReturnValue(staleBody.promise)
      const staleValidation = deferred<Response>()
      const fetch = stubFetch()
        .mockResolvedValueOnce(stale)
        .mockReturnValueOnce(staleValidation.promise)
        .mockResolvedValueOnce(bookResponse())
        .mockResolvedValueOnce(unchanged())
      preloadBook('old')
      const taken = takeBookPreload('old', live)
      expect(taken).toBeInstanceOf(Promise)
      await vi.advanceTimersByTimeAsync(0)
      expect(readStaleBody).toHaveBeenCalledOnce()

      clearBookPreload('other')
      const signal = fetch.mock.calls[0][1]?.signal
      expect(signal?.aborted).toBe(false)
      const work = invalidation === 'clear' ? 'old' : 'new'
      if (invalidation === 'clear') clearBookPreload('old')
      preloadBook(work)
      expect(signal?.aborted).toBe(true)
      await expect(taken).resolves.toBeUndefined()

      expect(fetch.mock.calls[1][1]?.signal?.aborted).toBe(true)
      staleValidation.resolve(unchanged())
      staleBody.resolve(new Blob(['obsolete']))
      await vi.advanceTimersByTimeAsync(0)
      expect(await (await takeBookPreload(work, live))?.text()).toBe(bookBytes)
    },
  )

  it('abandonment wakes a claimed opening without a fallback', async () => {
    const response = deferred<Response>()
    const fetch = stubFetch().mockReturnValue(response.promise)
    preloadBook('w')
    const taken = takeBookPreload('w', live)
    expect(taken).toBeInstanceOf(Promise)
    const signal = fetch.mock.calls[0][1]?.signal

    leaveBookPreload('other')
    expect(signal?.aborted).toBe(false)
    leaveBookPreload('w')
    expect(signal?.aborted).toBe(true)
    await expect(taken).rejects.toMatchObject({ name: 'AbortError' })
    expect(takeBookPreload('w', live)).toBeUndefined()
  })

  it('tries the normal foreground GET when a claimed speculative request returns a delayed 401', async () => {
    const response = deferred<Response>()
    const fetch = stubFetch()
      .mockReturnValueOnce(response.promise)
      .mockResolvedValueOnce(bookResponse())
    const signedOut = vi.fn()
    whenSignedOut(signedOut)
    preloadBook('w')
    const opening = openBook('w', () => true)
    response.resolve(new Response(null, { status: 401 }))

    await expect(opening).resolves.toEqual({ work: '坊っちゃん' })
    expect(signedOut).not.toHaveBeenCalled()
    expect(fetch.mock.calls[1]).toEqual(['/api/works/w/book'])
    expect(takeBookPreload('w', live)).toBeUndefined()
  })

  it('treats a 401 after the deadline as a miss before the timer runs', async () => {
    const response = deferred<Response>()
    const fetch = stubFetch().mockReturnValue(response.promise)
    const signedOut = vi.fn()
    whenSignedOut(signedOut)
    preloadBook('w')
    const taken = takeBookPreload('w', live)
    expect(taken).toBeInstanceOf(Promise)

    vi.setSystemTime(Date.now() + 30_001)
    const signal = fetch.mock.calls[0][1]?.signal
    expect(signal?.aborted).toBe(false)
    response.resolve(new Response(null, { status: 401 }))

    await expect.soft(taken).resolves.toBeUndefined()
    expect(signedOut).not.toHaveBeenCalled()
    expect(signal?.aborted).toBe(true)
    expect(takeBookPreload('w', live)).toBeUndefined()
  })

  it('handles an unclaimed 401 without an unhandled rejection', async () => {
    stubFetch().mockResolvedValue(new Response(null, { status: 401 }))
    const signedOut = vi.fn()
    whenSignedOut(signedOut)
    preloadBook('w')

    await vi.advanceTimersByTimeAsync(0)
    expect(signedOut).not.toHaveBeenCalled()
    expect(takeBookPreload('w', live)).toBeUndefined()
  })
})
