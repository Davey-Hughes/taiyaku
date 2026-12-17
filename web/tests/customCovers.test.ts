import { afterEach, describe, expect, it, vi } from 'vitest'
import { Unauthenticated, whenSignedOut } from '../src/api'
import {
  CUSTOM_COVER_ACCEPT,
  deleteEditionCover,
  deleteSeriesCover,
  deleteWorkCover,
  MAX_CUSTOM_COVER_BYTES,
  uploadEditionCover,
  uploadSeriesCover,
  uploadWorkCover,
} from '../src/customCovers'

function sizedFile(name: string, type: string, size: number): File {
  const file = new File(['cover-bytes'], name, { type })
  Object.defineProperty(file, 'size', { value: size, configurable: true })
  return file
}

describe('customCovers', () => {
  afterEach(() => {
    vi.unstubAllGlobals()
    whenSignedOut(() => {})
  })

  it('exports the expected max size and accept list', () => {
    expect(MAX_CUSTOM_COVER_BYTES).toBe(16 * 1024 * 1024)
    expect(CUSTOM_COVER_ACCEPT).toBe(
      'image/jpeg,image/png,image/webp,image/gif,image/avif,image/jxl,.jxl',
    )
  })

  it.each([
    [
      'work',
      '/api/library/works/work%20one/cover',
      (file: File) => uploadWorkCover('work one', file),
    ],
    [
      'edition',
      '/api/library/works/work%20one/en%20alt/cover',
      (file: File) => uploadEditionCover('work one', 'en alt', file),
    ],
    [
      'series',
      '/api/library/series/42/cover',
      (file: File) => uploadSeriesCover(42, file),
    ],
  ] as const)(
    'uploads raw %s cover via PUT with Content-Type and parses result',
    async (_, expectedPath, upload) => {
      const payload = { cover: `${expectedPath}?v=abc`, custom_cover: true }
      const fetchMock = vi
        .fn()
        .mockResolvedValue(
          new Response(JSON.stringify(payload), { status: 200 }),
        )
      vi.stubGlobal('fetch', fetchMock)

      const file = new File(['png-bytes'], 'cover.png', { type: 'image/png' })
      await expect(upload(file)).resolves.toEqual(payload)

      expect(fetchMock).toHaveBeenCalledTimes(1)
      const [url, init] = fetchMock.mock.calls[0] as [string, RequestInit]
      expect(url).toBe(expectedPath)
      expect(init.method).toBe('PUT')
      expect(init.body).toBe(file)
      expect(new Headers(init.headers).get('content-type')).toBe('image/png')
    },
  )

  it('falls back to application/octet-stream when File.type is empty (e.g. .jxl)', async () => {
    const fetchMock = vi.fn().mockResolvedValue(
      new Response(
        JSON.stringify({
          cover: '/api/library/works/w/cover?v=1',
          custom_cover: true,
        }),
        { status: 200 },
      ),
    )
    vi.stubGlobal('fetch', fetchMock)

    const file = new File(['jxl-bytes'], 'cover.jxl', { type: '' })
    await uploadWorkCover('w', file)

    const [, init] = fetchMock.mock.calls[0] as [string, RequestInit]
    expect(new Headers(init.headers).get('content-type')).toBe(
      'application/octet-stream',
    )
  })

  it('allows exactly 16 MiB and rejects > 16 MiB client-side before calling fetch', async () => {
    const fetchMock = vi.fn().mockImplementation(
      () =>
        new Response(
          JSON.stringify({
            cover: '/api/library/works/w/cover?v=1',
            custom_cover: true,
          }),
          { status: 200 },
        ),
    )
    vi.stubGlobal('fetch', fetchMock)

    const exact = sizedFile('exact.png', 'image/png', MAX_CUSTOM_COVER_BYTES)
    await expect(uploadWorkCover('w', exact)).resolves.toEqual({
      cover: '/api/library/works/w/cover?v=1',
      custom_cover: true,
    })
    expect(fetchMock).toHaveBeenCalledTimes(1)

    fetchMock.mockClear()
    const tooBig = sizedFile(
      'huge.png',
      'image/png',
      MAX_CUSTOM_COVER_BYTES + 1,
    )
    await expect(uploadWorkCover('w', tooBig)).rejects.toThrow(/16 MiB/)
    await expect(uploadEditionCover('w', 'raw', tooBig)).rejects.toThrow(
      /16 MiB/,
    )
    await expect(uploadSeriesCover(7, tooBig)).rejects.toThrow(/16 MiB/)
    expect(fetchMock).not.toHaveBeenCalled()
  })

  it.each([
    [
      'work',
      '/api/library/works/work%20one/cover',
      () => deleteWorkCover('work one'),
    ],
    [
      'edition',
      '/api/library/works/work%20one/en%20alt/cover',
      () => deleteEditionCover('work one', 'en alt'),
    ],
    ['series', '/api/library/series/42/cover', () => deleteSeriesCover(42)],
  ] as const)(
    'deletes %s cover via DELETE and parses fallback result',
    async (_, expectedPath, remove) => {
      const payload = { cover: null, custom_cover: false }
      const fetchMock = vi
        .fn()
        .mockResolvedValue(
          new Response(JSON.stringify(payload), { status: 200 }),
        )
      vi.stubGlobal('fetch', fetchMock)

      await expect(remove()).resolves.toEqual(payload)

      expect(fetchMock).toHaveBeenCalledTimes(1)
      const [url, init] = fetchMock.mock.calls[0] as [string, RequestInit]
      expect(url).toBe(expectedPath)
      expect(init.method).toBe('DELETE')
    },
  )

  it('parses JSON { error } messages cleanly on PUT and DELETE failures', async () => {
    vi.stubGlobal(
      'fetch',
      vi
        .fn()
        .mockResolvedValueOnce(
          new Response(
            JSON.stringify({ error: 'SVG images are not supported' }),
            {
              status: 415,
              headers: { 'content-type': 'application/json' },
            },
          ),
        )
        .mockResolvedValueOnce(
          new Response(
            JSON.stringify({
              error: 'this library is in memory and has no directory',
            }),
            {
              status: 409,
              headers: { 'content-type': 'application/json' },
            },
          ),
        ),
    )

    const file = new File(['<svg/>'], 'bad.svg', { type: 'image/svg+xml' })
    await expect(uploadWorkCover('w', file)).rejects.toThrow(
      'SVG images are not supported',
    )
    await expect(deleteSeriesCover(5)).rejects.toThrow(
      'this library is in memory and has no directory',
    )
  })

  it('handles plain-text refusals, proxy HTML responses, and 401 sign-out cleanly', async () => {
    const signedOut = vi.fn()
    whenSignedOut(signedOut)

    vi.stubGlobal(
      'fetch',
      vi
        .fn()
        .mockResolvedValueOnce(
          new Response("this route is an administrator's", { status: 403 }),
        )
        .mockResolvedValueOnce(
          new Response('<html><body>502 Bad Gateway</body></html>', {
            status: 502,
          }),
        )
        .mockResolvedValueOnce(new Response('unauthorized', { status: 401 })),
    )

    await expect(deleteWorkCover('w')).rejects.toThrow(
      "this route is an administrator's",
    )
    await expect(deleteEditionCover('w', 'raw')).rejects.toThrow(
      'the server answered 502',
    )
    await expect(
      uploadSeriesCover(1, new File(['x'], 'a.png', { type: 'image/png' })),
    ).rejects.toBeInstanceOf(Unauthenticated)
    expect(signedOut).toHaveBeenCalledTimes(1)
  })
})
