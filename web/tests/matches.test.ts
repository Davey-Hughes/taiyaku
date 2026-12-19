import { afterEach, describe, expect, it, vi } from 'vitest'
import {
  deleteChapterPlacement,
  putChapterPlacement,
  splitChapterMatch,
  splitMatch,
  undoChapterSplit,
  undoSplit,
} from '../src/matches'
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

describe('the content match client', () => {
  it('splits by POST to the pair’s address, the body naming the work and the edition pressed', async () => {
    const sent = serve(() => json({ split: [7, 8], derive: emptyDerive }))
    await expect(splitMatch(7, 'ruridragon-v02', 'ja')).resolves.toEqual({
      split: [7, 8],
      derive: emptyDerive,
    })
    expect(sent.map(({ url, init }) => [url, init?.method])).toEqual([
      ['/api/library/matches/7/split', 'POST'],
    ])
    expect(JSON.parse(String(sent[0].init?.body))).toEqual({
      work: 'ruridragon-v02',
      edition: 'ja',
    })
  })

  it('undoes by DELETE of the same address, with no body', async () => {
    const sent = serve(() => json({ derive: emptyDerive }))
    await expect(undoSplit(9)).resolves.toEqual({ derive: emptyDerive })
    expect(sent.map(({ url, init }) => [url, init?.method])).toEqual([
      ['/api/library/matches/9/split', 'DELETE'],
    ])
    expect(sent[0].init?.body).toBeUndefined()
  })

  it('carries a refusal’s status and body into what it throws', async () => {
    const refusal = {
      error:
        'a scan or another library job is running; split again once it has finished',
    }
    serve(() => json(refusal, 409))
    await expect(splitMatch(7, 'ruridragon-v02', 'ja')).rejects.toThrow(
      `/api/library/matches/7/split: 409 ${JSON.stringify(refusal)}`,
    )
    await expect(undoSplit(9)).rejects.toThrow(
      `/api/library/matches/9/split: 409 ${JSON.stringify(refusal)}`,
    )
  })

  it('splits a chapter match by POST to /api/library/chapter-matches/{id}/split', async () => {
    const sent = serve(() => json({ split: [11, 12], derive: emptyDerive }))
    await expect(splitChapterMatch(11)).resolves.toEqual({
      split: [11, 12],
      derive: emptyDerive,
    })
    expect(sent.map(({ url, init }) => [url, init?.method])).toEqual([
      ['/api/library/chapter-matches/11/split', 'POST'],
    ])
    expect(sent[0].init?.body).toBeUndefined()
  })

  it('undoes a chapter split by DELETE to /api/library/chapter-matches/{id}/split', async () => {
    const sent = serve(() => json({ derive: emptyDerive }))
    await expect(undoChapterSplit(11)).resolves.toEqual({ derive: emptyDerive })
    expect(sent.map(({ url, init }) => [url, init?.method])).toEqual([
      ['/api/library/chapter-matches/11/split', 'DELETE'],
    ])
    expect(sent[0].init?.body).toBeUndefined()
  })

  it('places a chapter by hand via PUT /api/library/chapters/{sha256}/placement', async () => {
    const sha = 'a'.repeat(64)
    const sent = serve(() => json({ derive: emptyDerive }))
    await expect(putChapterPlacement(sha, 'Frieren', 1.5)).resolves.toEqual({
      derive: emptyDerive,
    })
    expect(sent.map(({ url, init }) => [url, init?.method])).toEqual([
      [`/api/library/chapters/${sha}/placement`, 'PUT'],
    ])
    expect(JSON.parse(String(sent[0].init?.body))).toEqual({
      series: 'Frieren',
      volume: 1.5,
    })
  })

  it('removes a hand chapter placement via DELETE /api/library/chapters/{sha256}/placement', async () => {
    const sha = 'b'.repeat(64)
    const sent = serve(() => json({ derive: emptyDerive }))
    await expect(deleteChapterPlacement(sha)).resolves.toEqual({
      derive: emptyDerive,
    })
    expect(sent.map(({ url, init }) => [url, init?.method])).toEqual([
      [`/api/library/chapters/${sha}/placement`, 'DELETE'],
    ])
    expect(sent[0].init?.body).toBeUndefined()
  })

  it('propagates HTTP errors from chapter curation routes', async () => {
    const sha = 'c'.repeat(64)
    const busy = { error: 'a scan or another library job is running' }
    serve(() => json(busy, 409))
    await expect(splitChapterMatch(11)).rejects.toThrow(
      `/api/library/chapter-matches/11/split: 409 ${JSON.stringify(busy)}`,
    )
    await expect(undoChapterSplit(11)).rejects.toThrow(
      `/api/library/chapter-matches/11/split: 409 ${JSON.stringify(busy)}`,
    )
    await expect(putChapterPlacement(sha, 'Frieren', 1)).rejects.toThrow(
      `/api/library/chapters/${sha}/placement: 409 ${JSON.stringify(busy)}`,
    )
    await expect(deleteChapterPlacement(sha)).rejects.toThrow(
      `/api/library/chapters/${sha}/placement: 409 ${JSON.stringify(busy)}`,
    )
  })
})
