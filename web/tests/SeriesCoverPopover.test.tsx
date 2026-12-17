import { act } from 'react'
import { MemoryRouter, useNavigate } from 'react-router'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import {
  CUSTOM_COVER_ACCEPT,
  MAX_CUSTOM_COVER_BYTES,
} from '../src/customCovers'
import type { SeriesCard } from '../src/library'
import { invalidateLibraryViews } from '../src/pageReads'
import { Reveals } from '../src/pageSlot'
import type { Entry } from '../src/reads'
import { SeriesCoverPopover } from '../src/SeriesCoverPopover.tsx'
import { deferred, flush } from './support/async'
import { press } from './support/input'
import { mount, rerender } from './support/mount'

vi.mock('../src/pageReads', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/pageReads')>()),
  invalidateLibraryViews: vi.fn(() => Promise.resolve()),
}))

function seriesCard(over: Partial<SeriesCard> = {}): SeriesCard {
  return {
    id: 7,
    title: 'Go-Toubun no Hanayome',
    author: 'Negi Haruba',
    works: 3,
    editions: 5,
    aligned: 1,
    added: 3,
    unread: 2,
    cover: '/api/works/gotoubun-v01/raw/pages/0/thumb?v=c0ffee-0-1',
    ...over,
  }
}

let go: ReturnType<typeof useNavigate> | undefined

function mountPopover(series: SeriesCard, reveals = 0, entry?: Entry<unknown>) {
  function Nav() {
    go = useNavigate()
    return null
  }
  const tree = (
    next: SeriesCard,
    nextReveals = 0,
    nextEntry?: Entry<unknown>,
  ) => (
    <Reveals.Provider value={nextReveals}>
      <MemoryRouter initialEntries={['/series/7']}>
        <Nav />
        <button type="button" className="outside-focus">
          Outside
        </button>
        <SeriesCoverPopover
          series={next}
          libraryFiltered={entry !== undefined}
          scopedEntry={nextEntry}
        />
      </MemoryRouter>
    </Reveals.Provider>
  )
  return {
    host: mount(tree(series, reveals, entry)),
    update: (next: SeriesCard, nextReveals = 0, nextEntry?: Entry<unknown>) =>
      rerender(tree(next, nextReveals, nextEntry)),
  }
}

function coverButton(host: HTMLElement): HTMLButtonElement {
  const button = host.querySelector<HTMLButtonElement>(
    'button.series-cover-button',
  )
  if (!button) throw new Error('no Cover button')
  return button
}

function panelOf(host: HTMLElement): HTMLElement {
  const id = coverButton(host).getAttribute('aria-controls')
  const panel = id ? document.getElementById(id) : null
  if (!panel || !host.contains(panel)) throw new Error('Cover controls nothing')
  return panel
}

async function openCover(host: HTMLElement): Promise<HTMLElement> {
  const panel = panelOf(host)
  expect(panel.hidden).toBe(true)
  await press(coverButton(host))
  expect(coverButton(host).getAttribute('aria-expanded')).toBe('true')
  expect(panel.hidden).toBe(false)
  return panel
}

function buttonNamed(panel: HTMLElement, label: string) {
  return [...panel.querySelectorAll<HTMLButtonElement>('button')].find(
    (b) => b.textContent === label,
  )
}

async function pickFile(panel: HTMLElement, file: File) {
  const input = panel.querySelector<HTMLInputElement>('input[type="file"]')
  if (!input) throw new Error('no cover file input')
  Object.defineProperty(input, 'files', { value: [file], configurable: true })
  await flush(() => {
    input.dispatchEvent(new Event('change', { bubbles: true }))
  })
  return input
}

describe('SeriesCoverPopover', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    go = undefined
  })

  afterEach(() => {
    vi.unstubAllGlobals()
  })

  it.each(['a successful retry', 'a newer upload'])(
    'keeps a failed scoped refresh pending until %s',
    async (recovery) => {
      const custom = '/api/library/series/7/cover?v=before'
      const replacement = '/api/library/series/7/cover?v=new'
      const series = seriesCard({ cover: custom, custom_cover: true })
      const kept = { answer: { series }, failure: undefined, stale: false }
      const fetchMock = vi
        .fn()
        .mockResolvedValueOnce(
          new Response(
            JSON.stringify({
              cover: '/api/works/other/raw/pages/0/thumb',
              custom_cover: false,
            }),
          ),
        )
        .mockResolvedValueOnce(
          new Response(
            JSON.stringify({
              cover: replacement,
              custom_cover: true,
            }),
          ),
        )
      vi.stubGlobal('fetch', fetchMock)
      const { host, update } = mountPopover(series, 0, kept)
      const panel = await openCover(host)
      const preview = () =>
        panel.querySelector('.series-cover-preview img')?.getAttribute('src')
      await press(buttonNamed(panel, 'Reset to volume cover')!)
      expect(preview()).toBeUndefined()

      await flush(() =>
        update(series, 0, { ...kept, failure: new Error('offline') }),
      )
      expect(preview()).toBeUndefined()
      const upload = buttonNamed(panel, 'Upload cover')
      expect(upload?.disabled).toBe(false)

      if (recovery === 'a newer upload') {
        await pickFile(
          panel,
          new File(['png'], 'cover.png', { type: 'image/png' }),
        )
        expect(preview()).toContain(replacement)
      }
      await flush(() => update(series, 0, { ...kept }))
      expect(preview()).toContain(
        recovery === 'a newer upload' ? replacement : custom,
      )
      expect(buttonNamed(panel, 'Replace cover')?.disabled).toBe(false)
      expect(buttonNamed(panel, 'Reset to volume cover')?.disabled).toBe(false)

      await flush(() => update(series, 0, { ...kept, stale: true }))
      expect(preview()).toContain(
        recovery === 'a newer upload' ? replacement : custom,
      )
    },
  )

  it('acts as a disclosure matching ViewMenu and closes on Escape, outside pointer, outside focus, navigation, and reveal', async () => {
    const { host, update } = mountPopover(seriesCard())
    const button = coverButton(host)
    expect(button.textContent).toBe('Cover')
    expect(button.getAttribute('aria-expanded')).toBe('false')
    expect(button.hasAttribute('aria-haspopup')).toBe(false)

    const panel = panelOf(host)
    expect(panel.hasAttribute('role')).toBe(false)
    expect(panel.hasAttribute('aria-label')).toBe(false)
    expect(
      button.compareDocumentPosition(panel) & Node.DOCUMENT_POSITION_FOLLOWING,
    ).toBeTruthy()
    expect(panel.querySelector('img')?.getAttribute('loading')).toBe('lazy')

    await openCover(host)
    expect(panel.querySelector('img')?.getAttribute('loading')).toBe('eager')

    // Pointer inside panel keeps it open.
    await flush(() => {
      panel.dispatchEvent(new Event('pointerdown', { bubbles: true }))
    })
    expect(panel.hidden).toBe(false)

    // Escape closes and returns focus to Cover button, stopping propagation.
    const upload = buttonNamed(panel, 'Upload cover')!
    upload.focus()
    const parentEsc = vi.fn()
    document.body.addEventListener('keydown', parentEsc)
    try {
      await flush(() => {
        document.dispatchEvent(
          new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }),
        )
      })
    } finally {
      document.body.removeEventListener('keydown', parentEsc)
    }
    expect(panel.hidden).toBe(true)
    expect(button.getAttribute('aria-expanded')).toBe('false')
    expect(document.activeElement).toBe(button)
    expect(parentEsc).not.toHaveBeenCalled()

    // Reopen and close on outside pointerdown.
    await openCover(host)
    await flush(() => {
      document.body.dispatchEvent(new Event('pointerdown', { bubbles: true }))
    })
    expect(panel.hidden).toBe(true)

    // Reopen, focus inside keeps it open, focus outside closes it.
    await openCover(host)
    await flush(() => {
      buttonNamed(panel, 'Upload cover')?.focus()
      panel.dispatchEvent(new FocusEvent('focusin', { bubbles: true }))
    })
    expect(panel.hidden).toBe(false)
    const outside = host.querySelector<HTMLButtonElement>('.outside-focus')!
    await flush(() => {
      outside.focus()
      outside.dispatchEvent(new FocusEvent('focusin', { bubbles: true }))
    })
    expect(panel.hidden).toBe(true)

    // Navigation closes and returns focus from inside panel to Cover button.
    await openCover(host)
    buttonNamed(panel, 'Upload cover')?.focus()
    await flush(() => {
      void go?.('/series/9')
    })
    expect(panel.hidden).toBe(true)
    expect(document.activeElement).toBe(button)

    // Toggle closes on second click, and useOnReveal closes when revealed.
    await openCover(host)
    await press(button)
    expect(panel.hidden).toBe(true)

    await openCover(host)
    // Re-mounting the same Nav identity via update keeps SeriesCoverPopover mounted.
    update(seriesCard(), 1)
    expect(panel.hidden).toBe(true)
  })

  it('shows current series cover preview or missing placeholder, uploads, invalidates views, and resets', async () => {
    const uploadDeferred = deferred<Response>()
    const deleteDeferred = deferred<Response>()
    const fetchMock = vi
      .fn()
      .mockReturnValueOnce(uploadDeferred.promise)
      .mockReturnValueOnce(deleteDeferred.promise)
    vi.stubGlobal('fetch', fetchMock)

    const { host } = mountPopover(
      seriesCard({ cover: null, custom_cover: false }),
    )
    const panel = await openCover(host)

    expect(
      panel.querySelector('.series-cover-preview .cover-missing'),
    ).not.toBeNull()
    expect(panel.querySelector('.cover-missing-title')?.textContent).toBe(
      'Go-Toubun no Hanayome',
    )
    expect(panel.querySelector('.cover-missing-author')?.textContent).toBe(
      'Negi Haruba',
    )
    expect(buttonNamed(panel, 'Upload cover')).toBeDefined()
    expect(buttonNamed(panel, 'Reset to volume cover')).toBeUndefined()

    const fileInput =
      panel.querySelector<HTMLInputElement>('input[type="file"]')!
    expect(fileInput.accept).toBe(CUSTOM_COVER_ACCEPT)
    const clickSpy = vi.spyOn(fileInput, 'click').mockImplementation(() => {})
    await press(buttonNamed(panel, 'Upload cover')!)
    expect(clickSpy).toHaveBeenCalledTimes(1)
    clickSpy.mockRestore()

    const file = new File(['webp'], 'series.webp', { type: 'image/webp' })
    await pickFile(panel, file)
    expect(fileInput.value).toBe('')
    expect(buttonNamed(panel, 'Uploading…')?.disabled).toBe(true)
    expect(fetchMock).toHaveBeenCalledTimes(1)
    const [putUrl, putInit] = fetchMock.mock.calls[0] as [string, RequestInit]
    expect(putUrl).toBe('/api/library/series/7/cover')
    expect(putInit.method).toBe('PUT')
    expect(putInit.body).toBe(file)

    await act(async () => {
      uploadDeferred.resolve(
        new Response(
          JSON.stringify({
            cover: '/api/library/series/7/cover?v=deadbeef',
            custom_cover: true,
          }),
          { status: 200 },
        ),
      )
      await Promise.resolve()
      await Promise.resolve()
    })

    expect(invalidateLibraryViews).toHaveBeenCalledTimes(1)
    expect(panel.hidden).toBe(false)
    expect(
      panel.querySelector('.series-cover-preview img')?.getAttribute('src'),
    ).toContain('/api/library/series/7/cover?v=deadbeef')
    expect(buttonNamed(panel, 'Replace cover')).toBeDefined()
    const resetButton = buttonNamed(panel, 'Reset to volume cover')
    expect(resetButton).toBeDefined()

    await press(resetButton!)
    expect(buttonNamed(panel, 'Resetting…')?.disabled).toBe(true)
    expect(buttonNamed(panel, 'Replace cover')?.disabled).toBe(true)
    expect(fetchMock).toHaveBeenCalledTimes(2)
    const [delUrl, delInit] = fetchMock.mock.calls[1] as [string, RequestInit]
    expect(delUrl).toBe('/api/library/series/7/cover')
    expect(delInit.method).toBe('DELETE')

    await act(async () => {
      deleteDeferred.resolve(
        new Response(
          JSON.stringify({
            cover: '/api/works/gotoubun-v01/raw/pages/0/thumb?v=1',
            custom_cover: false,
          }),
          { status: 200 },
        ),
      )
      await Promise.resolve()
      await Promise.resolve()
    })

    expect(invalidateLibraryViews).toHaveBeenCalledTimes(2)
    expect(
      panel.querySelector('.series-cover-preview img')?.getAttribute('src'),
    ).toContain('/api/works/gotoubun-v01/raw/pages/0/thumb?v=1')
    expect(buttonNamed(panel, 'Upload cover')).toBeDefined()
    expect(buttonNamed(panel, 'Reset to volume cover')).toBeUndefined()
  })

  it('keeps post-upload local override if a background series refresh landed mid-upload, and clears to placeholder when reset returns null', async () => {
    const uploadDeferred = deferred<Response>()
    const fetchMock = vi
      .fn()
      .mockReturnValueOnce(uploadDeferred.promise)
      .mockResolvedValueOnce(
        new Response(JSON.stringify({ cover: null, custom_cover: false }), {
          status: 200,
        }),
      )
    vi.stubGlobal('fetch', fetchMock)

    const initial = seriesCard({ custom_cover: false })
    const { host, update } = mountPopover(initial)
    const panel = await openCover(host)

    await pickFile(panel, new File(['jxl'], 'series.jxl', { type: '' }))
    // Background refresh lands mid-upload with pre-upload state.
    update(seriesCard({ custom_cover: false }))

    await act(async () => {
      uploadDeferred.resolve(
        new Response(
          JSON.stringify({
            cover: '/api/library/series/7/cover?v=fresh',
            custom_cover: true,
          }),
          { status: 200 },
        ),
      )
      await Promise.resolve()
      await Promise.resolve()
    })

    expect(
      panel.querySelector('.series-cover-preview img')?.getAttribute('src'),
    ).toContain('/api/library/series/7/cover?v=fresh')
    expect(buttonNamed(panel, 'Replace cover')).toBeDefined()
    expect(buttonNamed(panel, 'Reset to volume cover')).toBeDefined()

    // Reset returns cover: null -> missing placeholder shown immediately.
    await press(buttonNamed(panel, 'Reset to volume cover')!)
    expect(
      panel.querySelector('.series-cover-preview .cover-missing'),
    ).not.toBeNull()
    expect(buttonNamed(panel, 'Upload cover')).toBeDefined()
    expect(buttonNamed(panel, 'Reset to volume cover')).toBeUndefined()
  })

  it('rejects > 16 MiB files client-side, displays role="alert" on failures, ignores empty/concurrent selections, and clears alert on close', async () => {
    const uploadDeferred = deferred<Response>()
    const fetchMock = vi
      .fn()
      .mockReturnValueOnce(uploadDeferred.promise)
      .mockResolvedValueOnce(
        new Response(JSON.stringify({ error: 'cannot reset right now' }), {
          status: 500,
          headers: { 'content-type': 'application/json' },
        }),
      )
    vi.stubGlobal('fetch', fetchMock)

    const { host } = mountPopover(seriesCard({ custom_cover: true }))
    const panel = await openCover(host)
    expect(buttonNamed(panel, 'Replace cover')).toBeDefined()
    expect(buttonNamed(panel, 'Reset to volume cover')).toBeDefined()

    // Empty file list is ignored.
    const fileInput =
      panel.querySelector<HTMLInputElement>('input[type="file"]')!
    Object.defineProperty(fileInput, 'files', { value: [], configurable: true })
    await flush(() => {
      fileInput.dispatchEvent(new Event('change', { bubbles: true }))
    })
    expect(fetchMock).not.toHaveBeenCalled()

    // > 16 MiB rejected client-side before fetch.
    const big = new File(['x'], 'huge.png', { type: 'image/png' })
    Object.defineProperty(big, 'size', {
      value: MAX_CUSTOM_COVER_BYTES + 1,
      configurable: true,
    })
    await pickFile(panel, big)
    expect(fileInput.value).toBe('')
    expect(fetchMock).not.toHaveBeenCalled()
    expect(invalidateLibraryViews).not.toHaveBeenCalled()
    expect(panel.querySelector('[role="alert"]')?.textContent).toMatch(/16 MiB/)

    // Concurrent file picks while one upload is in flight only send once.
    await pickFile(panel, new File(['a'], 'a.png', { type: 'image/png' }))
    await pickFile(panel, new File(['b'], 'b.png', { type: 'image/png' }))
    expect(fetchMock).toHaveBeenCalledTimes(1)

    await act(async () => {
      uploadDeferred.resolve(
        new Response(JSON.stringify({ error: 'corrupt image bytes' }), {
          status: 400,
          headers: { 'content-type': 'application/json' },
        }),
      )
      await Promise.resolve()
      await Promise.resolve()
    })
    expect(panel.querySelector('[role="alert"]')?.textContent).toBe(
      'corrupt image bytes',
    )
    expect(invalidateLibraryViews).not.toHaveBeenCalled()
    expect(buttonNamed(panel, 'Replace cover')?.disabled).toBe(false)

    await press(buttonNamed(panel, 'Reset to volume cover')!)
    expect(fetchMock).toHaveBeenCalledTimes(2)
    expect(panel.querySelector('[role="alert"]')?.textContent).toBe(
      'cannot reset right now',
    )
    expect(invalidateLibraryViews).not.toHaveBeenCalled()

    // Closing clears alert.
    await press(coverButton(host))
    expect(panel.hidden).toBe(true)
    expect(panel.querySelector('[role="alert"]')).toBeNull()
  })
})
