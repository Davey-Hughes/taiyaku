import { afterEach, describe, expect, it, vi } from 'vitest'
import { copyPage, copyThumb, pickCopy, unpickCopy } from '../src/copies'
import { emptyDerive } from './support/derive'

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { 'content-type': 'application/json' },
  })

/** Stubs `fetch` to answer every request with `answer`, and keeps each. */
function serve(answer: () => Response) {
  const sent: { url: string; init: RequestInit | undefined }[] = []
  vi.stubGlobal('fetch', (input: RequestInfo | URL, init?: RequestInit) => {
    sent.push({ url: String(input), init })
    return Promise.resolve(answer())
  })
  return sent
}

afterEach(() => {
  vi.unstubAllGlobals()
})

/** A copy's digest, which names the pick in the address. */
const DIGEST = 'a1'.repeat(32)

describe('the copies client', () => {
  it('picks by POST to the copy’s address, the body naming the work and the edition it is a copy in', async () => {
    const sent = serve(() => json({ derive: emptyDerive }))
    await expect(pickCopy(DIGEST, 'oshinoko-v01', 'raw')).resolves.toEqual({
      derive: emptyDerive,
    })
    expect(sent.map(({ url, init }) => [url, init?.method])).toEqual([
      [`/api/library/copies/${DIGEST}/pick`, 'POST'],
    ])
    expect(JSON.parse(String(sent[0].init?.body))).toEqual({
      work: 'oshinoko-v01',
      edition: 'raw',
    })
  })

  it('drops a pick by DELETE of the same address, with no body', async () => {
    const sent = serve(() => json({ derive: emptyDerive }))
    await expect(unpickCopy(DIGEST)).resolves.toEqual({ derive: emptyDerive })
    expect(sent.map(({ url, init }) => [url, init?.method])).toEqual([
      [`/api/library/copies/${DIGEST}/pick`, 'DELETE'],
    ])
    expect(sent[0].init?.body).toBeUndefined()
  })

  it('carries a refusal’s status and body into what it throws', async () => {
    const refusal = {
      error:
        'a scan or another library job is running; show this copy again once it has finished',
    }
    serve(() => json(refusal, 409))
    await expect(pickCopy(DIGEST, 'oshinoko-v01', 'raw')).rejects.toThrow(
      `/api/library/copies/${DIGEST}/pick: 409 ${JSON.stringify(refusal)}`,
    )
    await expect(unpickCopy(DIGEST)).rejects.toThrow(
      `/api/library/copies/${DIGEST}/pick: 409 ${JSON.stringify(refusal)}`,
    )
  })

  it('builds page image URLs with optional width and URI-encoded digest', () => {
    expect(copyPage(DIGEST, 0)).toBe(`/api/library/copies/${DIGEST}/pages/0`)
    expect(copyPage(DIGEST, 14, 1200)).toBe(
      `/api/library/copies/${DIGEST}/pages/14?width=1200`,
    )
    expect(copyPage('ab/cd', 3, 200)).toBe(
      '/api/library/copies/ab%2Fcd/pages/3?width=200',
    )
    expect(copyPage(DIGEST, 14, undefined, `${DIGEST}-14-4-j1`)).toBe(
      `/api/library/copies/${DIGEST}/pages/14?v=${DIGEST}-14-4-j1`,
    )
    expect(copyPage(DIGEST, 14, 1200, `${DIGEST}-14-4-j1-xdeadbeef`)).toBe(
      `/api/library/copies/${DIGEST}/pages/14?width=1200&v=${DIGEST}-14-4-j1-xdeadbeef`,
    )
  })

  it('builds copy thumbnail URLs with optional version and URI-encoded digest', () => {
    expect(copyThumb(DIGEST)).toBe(`/api/library/copies/${DIGEST}/thumb`)
    expect(copyThumb('ab/cd')).toBe('/api/library/copies/ab%2Fcd/thumb')
    expect(copyThumb(DIGEST, `${DIGEST}-0-3-j1`)).toBe(
      `/api/library/copies/${DIGEST}/thumb?v=${DIGEST}-0-3-j1`,
    )
    expect(copyThumb(DIGEST, 'v with spaces')).toBe(
      `/api/library/copies/${DIGEST}/thumb?v=v%20with%20spaces`,
    )
  })
})
