import { act, createRef, useLayoutEffect, useRef, useState } from 'react'
import { MemoryRouter } from 'react-router'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import type { Me } from '../src/api'
import {
  CUSTOM_COVER_ACCEPT,
  MAX_CUSTOM_COVER_BYTES,
} from '../src/customCovers'
import { GateContext } from '../src/gate'
import * as library from '../src/library'
import { invalidateLibraryViews } from '../src/pageReads'
import {
  type Detail,
  type PanelState,
  useVolumePanel,
} from '../src/volumePanel'
import { VolumePanel } from '../src/VolumePanel.tsx'
import { deferred, flush } from './support/async'
import { press } from './support/input'
import { mount, rerender } from './support/mount'

vi.mock('../src/library', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/library')>()),
  work: vi.fn(),
}))

vi.mock('../src/pageReads', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/pageReads')>()),
  invalidateLibraryViews: vi.fn(() => Promise.resolve()),
}))

const ADMIN: Me = {
  user_id: 1,
  admin: true,
  can_download: true,
  can_stream: true,
  can_stamp: false,
}

const READER: Me = {
  ...ADMIN,
  admin: false,
}

function edition(over: Partial<library.EditionCard> = {}): library.EditionCard {
  return {
    key: 'raw',
    label: 'Manga (RAW)',
    members: 1,
    pages: 180,
    missing: 0,
    cover: null,
    ...over,
  }
}

function work(over: Partial<library.WorkCard> = {}): library.WorkCard {
  return {
    id: 1,
    slug: 'gotoubun-v01',
    title: 'Go-Toubun no Hanayome v01',
    volume: 1,
    aligned: false,
    pages: 180,
    editions: [edition()],
    opens: 'raw',
    unread: true,
    ...over,
  }
}

function stubState(
  slug: string,
  detail?: Detail,
  coverChanged = vi.fn(),
): PanelState {
  return {
    open: slug,
    detail: detail === undefined ? {} : { [slug]: detail },
    tile: createRef(),
    box: createRef(),
    boxRef: () => {},
    editor: createRef(),
    reveal: vi.fn(),
    toggle: vi.fn(),
    close: vi.fn(),
    closeForSelection: vi.fn(),
    leave: vi.fn(),
    stay: vi.fn(),
    refocus: () => () => {},
    forget: vi.fn(),
    coverFlags: {},
    coverWrites: { busy: new Map(), begin: () => undefined },
    coverChanged,
  }
}

describe('VolumePanel cover controls', () => {
  function FixturePanel({
    work: w,
    state,
    who,
  }: {
    work: library.WorkCard
    state: PanelState
    who?: Me
  }) {
    const { coverFlags, coverChanged, coverWrites } = useVolumePanel({
      follow: () => undefined,
      page: 1,
      backTo: () => null,
    })
    const [edited, setEdited] = useState<PanelState>()
    return (
      <MemoryRouter>
        <GateContext.Provider
          value={who === undefined ? undefined : { who, signOut: () => {} }}
        >
          <VolumePanel
            state={{
              ...state,
              coverFlags: edited === state ? coverFlags : state.coverFlags,
              coverWrites,
              coverChanged: (...change) => {
                setEdited(state)
                state.coverChanged(...change)
                coverChanged(...change)
              },
            }}
            work={w}
          />
        </GateContext.Provider>
      </MemoryRouter>
    )
  }

  function mountPanel(w: library.WorkCard, state: PanelState, who?: Me) {
    return mount(<FixturePanel work={w} state={state} who={who} />)
  }

  async function pickFile(host: HTMLElement, file: File) {
    const input = host.querySelector<HTMLInputElement>(
      '.cover-editor input[type="file"]',
    )
    if (input === null) throw new Error('no cover file input')
    Object.defineProperty(input, 'files', { value: [file], configurable: true })
    await flush(() => {
      input.dispatchEvent(new Event('change', { bubbles: true }))
    })
    return input
  }

  async function chooseTarget(host: HTMLElement, label: RegExp | string) {
    const select = host.querySelector<HTMLSelectElement>('.cover-editor select')
    if (select === null) throw new Error('no cover target select')
    const option = [...select.options].find((o) =>
      typeof label === 'string' ? o.text === label : label.test(o.text),
    )
    if (option === undefined) throw new Error(`no option matching ${label}`)
    await flush(() => {
      select.value = option.value
      select.dispatchEvent(new Event('change', { bubbles: true }))
    })
  }

  function buttonNamed(host: HTMLElement, label: string) {
    return [
      ...host.querySelectorAll<HTMLButtonElement>('.cover-editor button'),
    ].find((b) => b.textContent === label)
  }

  beforeEach(() => {
    vi.clearAllMocks()
    vi.mocked(library.work).mockReset()
  })

  afterEach(() => {
    vi.unstubAllGlobals()
  })

  it('draws the marks first, for an administrator and a reader', () => {
    const w = work()
    for (const who of [ADMIN, READER]) {
      const host = mountPanel(w, stubState(w.slug), who)
      expect(
        host.querySelector('.tile-panel')?.firstElementChild?.className,
        `admin: ${who.admin}`,
      ).toBe('volume-marks')
    }
  })

  it('hides cover controls for non-admin users and when no gate sits above the panel', () => {
    const w = work({ custom_cover: true })
    const detail: Detail = {
      alignments: [],
      editions: [edition({ custom_cover: true })],
      book: false,
      custom_cover: true,
    }

    const readerHost = mountPanel(w, stubState(w.slug, detail), READER)
    expect(readerHost.querySelector('.cover-editor')).toBeNull()
    expect(readerHost.querySelector('input[type="file"]')).toBeNull()
    expect(readerHost.textContent).not.toContain('Upload cover')
    expect(readerHost.textContent).not.toContain('Replace cover')
    expect(readerHost.textContent).not.toContain('Reset to built-in')

    const unauthenticatedHost = mountPanel(w, stubState(w.slug, detail))
    expect(unauthenticatedHost.querySelector('.cover-editor')).toBeNull()
  })

  it('single-edition admin omits target select, uploads directly, invalidates views, and resets only when work.custom_cover === true', async () => {
    const uploadDeferred = deferred<Response>()
    const deleteDeferred = deferred<Response>()
    const fetchMock = vi
      .fn()
      .mockReturnValueOnce(uploadDeferred.promise)
      .mockReturnValueOnce(deleteDeferred.promise)
    vi.stubGlobal('fetch', fetchMock)

    const w = work()
    let latestState!: PanelState
    vi.mocked(library.work)
      .mockResolvedValueOnce({
        ...w,
        alignments: [],
        series: { id: 7, title: 'Go-Toubun' },
        custom_cover: false,
        editions: [edition({ custom_cover: false })],
      })
      .mockResolvedValueOnce({
        ...w,
        alignments: [],
        series: { id: 7, title: 'Go-Toubun' },
        custom_cover: true,
        editions: [edition({ custom_cover: false })],
      })
      .mockResolvedValueOnce({
        ...w,
        alignments: [],
        series: { id: 7, title: 'Go-Toubun' },
        custom_cover: false,
        editions: [edition({ custom_cover: false })],
      })

    function Harness() {
      const state = useVolumePanel({
        follow: () => undefined,
        page: 1,
        backTo: () => null,
      })
      latestState = state
      return (
        <MemoryRouter>
          <GateContext.Provider value={{ who: ADMIN, signOut: () => {} }}>
            {state.open === w.slug && <VolumePanel state={state} work={w} />}
          </GateContext.Provider>
        </MemoryRouter>
      )
    }

    const host = mount(<Harness />)
    await flush(() => {
      latestState.reveal(w.slug)
    })

    expect(host.querySelector('.cover-editor select')).toBeNull()
    const fileInput = host.querySelector<HTMLInputElement>(
      '.cover-editor input[type="file"]',
    )
    expect(fileInput?.accept).toBe(CUSTOM_COVER_ACCEPT)
    expect(buttonNamed(host, 'Upload cover')).toBeDefined()
    expect(buttonNamed(host, 'Reset to built-in')).toBeUndefined()

    const clickSpy = vi.spyOn(fileInput!, 'click').mockImplementation(() => {})
    await press(buttonNamed(host, 'Upload cover')!)
    expect(clickSpy).toHaveBeenCalledTimes(1)
    clickSpy.mockRestore()

    const file = new File(['img'], 'cover.webp', { type: 'image/webp' })
    await pickFile(host, file)

    expect(fileInput?.value).toBe('')
    expect(buttonNamed(host, 'Uploading…')?.disabled).toBe(true)
    expect(fetchMock).toHaveBeenCalledTimes(1)
    const [putUrl, putInit] = fetchMock.mock.calls[0] as [string, RequestInit]
    expect(putUrl).toBe('/api/library/works/gotoubun-v01/cover')
    expect(putInit.method).toBe('PUT')
    expect(putInit.body).toBe(file)

    await act(async () => {
      uploadDeferred.resolve(
        new Response(
          JSON.stringify({
            cover: '/api/library/works/gotoubun-v01/cover?v=abc',
            custom_cover: true,
          }),
          { status: 200 },
        ),
      )
      await Promise.resolve()
      await Promise.resolve()
      await Promise.resolve()
    })

    expect(invalidateLibraryViews).toHaveBeenCalledTimes(1)
    expect(buttonNamed(host, 'Replace cover')).toBeDefined()
    const resetButton = buttonNamed(host, 'Reset to built-in')
    expect(resetButton).toBeDefined()

    await press(resetButton!)
    expect(buttonNamed(host, 'Resetting…')?.disabled).toBe(true)
    expect(buttonNamed(host, 'Replace cover')?.disabled).toBe(true)
    expect(fetchMock).toHaveBeenCalledTimes(2)
    const [delUrl, delInit] = fetchMock.mock.calls[1] as [string, RequestInit]
    expect(delUrl).toBe('/api/library/works/gotoubun-v01/cover')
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
      await Promise.resolve()
    })

    expect(invalidateLibraryViews).toHaveBeenCalledTimes(2)
    expect(buttonNamed(host, 'Upload cover')).toBeDefined()
    expect(buttonNamed(host, 'Reset to built-in')).toBeUndefined()
  })

  it('keeps confirmed work and edition changes across failed cover detail refreshes', async () => {
    const w = work({
      editions: [edition(), edition({ key: 'en', label: 'en' })],
    })
    const initial = { ...w, alignments: [], series: null, custom_cover: false }
    const duringUpload = deferred<library.WorkDetail>()
    const stale = deferred<library.WorkDetail>()
    const retry = deferred<library.WorkDetail>()
    const upload = deferred<Response>()
    vi.mocked(library.work)
      .mockResolvedValueOnce(initial)
      .mockReturnValueOnce(duringUpload.promise)
      .mockReturnValueOnce(stale.promise)
      .mockRejectedValueOnce(new Error('Work detail unavailable'))
      .mockRejectedValueOnce(new Error('Edition detail unavailable'))
      .mockReturnValueOnce(retry.promise)
    vi.stubGlobal(
      'fetch',
      vi
        .fn()
        .mockReturnValueOnce(upload.promise)
        .mockResolvedValueOnce(
          new Response('{"cover":null,"custom_cover":true}'),
        ),
    )

    let panel!: PanelState
    function Harness() {
      panel = useVolumePanel({
        follow: () => undefined,
        page: 1,
        backTo: () => null,
      })
      return (
        <MemoryRouter>
          <GateContext.Provider value={{ who: ADMIN, signOut: () => {} }}>
            {panel.open === w.slug && <VolumePanel state={panel} work={w} />}
          </GateContext.Provider>
        </MemoryRouter>
      )
    }

    const host = mount(<Harness />)
    await flush(() => panel.reveal(w.slug))
    const file = new File(['img'], 'cover.webp', { type: 'image/webp' })

    await pickFile(host, file)
    await flush(() => panel.forget(w.slug))
    await flush(() => duringUpload.resolve(initial))
    await flush(() => panel.forget(w.slug))
    await flush(() =>
      upload.resolve(new Response('{"cover":null,"custom_cover":true}')),
    )
    expect(host.textContent).toContain('Work detail unavailable')
    expect(buttonNamed(host, 'Reset to built-in')).toBeDefined()
    await flush(() => stale.resolve(initial))
    expect(host.textContent).toContain('Work detail unavailable')
    expect(buttonNamed(host, 'Reset to built-in')).toBeDefined()

    await chooseTarget(host, 'en')
    expect(host.textContent).toContain(
      'Inheriting the whole work’s custom cover',
    )
    expect(buttonNamed(host, 'Reset to built-in')).toBeUndefined()
    await pickFile(host, file)
    expect(host.textContent).toContain('Edition detail unavailable')
    expect(buttonNamed(host, 'Reset to built-in')).toBeDefined()
    await chooseTarget(host, 'Whole work (all editions)')
    expect(buttonNamed(host, 'Reset to built-in')).toBeDefined()

    await flush(() => panel.close())
    expect(host.querySelector('.cover-editor')).toBeNull()
    await flush(() => panel.reveal(w.slug))
    expect(host.textContent).toContain('Edition detail unavailable')
    expect(buttonNamed(host, 'Reset to built-in')).toBeDefined()
    await chooseTarget(host, 'en')
    expect(buttonNamed(host, 'Reset to built-in')).toBeDefined()
    await chooseTarget(host, 'Whole work (all editions)')

    await flush(() => panel.forget(w.slug))
    expect(buttonNamed(host, 'Reset to built-in')).toBeDefined()
    await flush(() => retry.resolve(initial))
    expect(host.textContent).not.toContain('Edition detail unavailable')
    expect(buttonNamed(host, 'Reset to built-in')).toBeUndefined()
    await chooseTarget(host, 'en')
    expect(buttonNamed(host, 'Reset to built-in')).toBeUndefined()
  })

  it('holds cover writes across remounts and releases them after a refused upload', async () => {
    const w = work()
    const other = work({ id: 2, slug: 'other-work' })
    const reset = deferred<Response>()
    const fetchMock = vi
      .fn()
      .mockReturnValueOnce(reset.promise)
      .mockImplementationOnce(
        async () => new Response('{"cover":null,"custom_cover":true}'),
      )
      .mockImplementationOnce(
        async () =>
          new Response('{"error":"upload refused"}', {
            status: 400,
            headers: { 'content-type': 'application/json' },
          }),
      )
      .mockImplementationOnce(
        async () => new Response('{"cover":null,"custom_cover":true}'),
      )
    vi.stubGlobal('fetch', fetchMock)
    vi.mocked(library.work).mockImplementation(async (slug) => ({
      ...(slug === w.slug ? w : other),
      alignments: [],
      series: null,
      custom_cover: slug === w.slug,
    }))
    let panel!: PanelState
    function Harness() {
      panel = useVolumePanel({
        follow: () => undefined,
        page: 1,
        backTo: () => null,
      })
      return (
        <MemoryRouter>
          <GateContext.Provider value={{ who: ADMIN, signOut: () => {} }}>
            {panel.open !== undefined && (
              <VolumePanel
                state={panel}
                work={panel.open === w.slug ? w : other}
              />
            )}
          </GateContext.Provider>
        </MemoryRouter>
      )
    }
    const host = mount(<Harness />)
    const file = new File(['cover'], 'cover.webp', { type: 'image/webp' })
    await flush(() => panel.reveal(w.slug))
    await press(buttonNamed(host, 'Reset to built-in')!)
    await flush(() => panel.close())
    expect(host.querySelector('.cover-editor')).toBeNull()
    await flush(() => panel.reveal(other.slug))
    expect(buttonNamed(host, 'Upload cover')?.disabled).toBe(false)
    await pickFile(host, file)
    expect(fetchMock.mock.calls[1]?.[0]).toBe(
      '/api/library/works/other-work/cover',
    )
    await flush(() => panel.reveal(w.slug))
    const disabled = buttonNamed(host, 'Replace cover')?.disabled
    await pickFile(host, file)
    expect(fetchMock).toHaveBeenCalledTimes(2)
    expect(disabled).toBe(true)

    vi.mocked(library.work).mockRejectedValue(
      new Error('Cover detail unavailable'),
    )
    await flush(() =>
      reset.resolve(new Response('{"cover":null,"custom_cover":false}')),
    )
    expect(buttonNamed(host, 'Reset to built-in')).toBeUndefined()
    expect(buttonNamed(host, 'Upload cover')?.disabled).toBe(false)
    await pickFile(host, file)
    expect(host.querySelector('.cover-failure')?.textContent).toBe(
      'upload refused',
    )
    expect(buttonNamed(host, 'Upload cover')?.disabled).toBe(false)
    await pickFile(host, file)
    expect(fetchMock).toHaveBeenCalledTimes(4)
    expect(buttonNamed(host, 'Reset to built-in')).toBeDefined()
  })

  it('uses refreshed tile editions when the detail read after a derive fails', async () => {
    const raw = edition({ key: 'raw', label: 'raw' })
    const w = work({ editions: [raw, edition({ key: 'en', label: 'en' })] })
    const changed = {
      ...w,
      editions: [raw, edition({ key: 'fr', label: 'fr' })],
    }
    vi.mocked(library.work)
      .mockResolvedValueOnce({
        ...w,
        alignments: [],
        series: null,
        editions: [{ ...raw, custom_cover: true }, w.editions[1]!],
      })
      .mockRejectedValueOnce(new Error('Derived detail unavailable'))

    let panel!: PanelState
    function Harness({ card }: { card: library.WorkCard }) {
      panel = useVolumePanel({
        follow: () => undefined,
        page: 1,
        backTo: () => null,
      })
      return (
        <MemoryRouter>
          <GateContext.Provider value={{ who: ADMIN, signOut: () => {} }}>
            {panel.open === card.slug && (
              <VolumePanel state={panel} work={card} />
            )}
          </GateContext.Provider>
        </MemoryRouter>
      )
    }

    const host = mount(<Harness card={w} />)
    await flush(() => panel.reveal(w.slug))
    await chooseTarget(host, 'en')
    await act(() => panel.forget(w.slug))
    rerender(<Harness card={changed} />)

    expect(host.textContent).toContain('Derived detail unavailable')
    const select = host.querySelector<HTMLSelectElement>('.cover-editor select')
    expect([...select!.options].map((option) => option.text)).toEqual([
      'Whole work (all editions)',
      'raw',
      'fr',
    ])
    expect(select?.selectedOptions[0]?.text).toBe('Whole work (all editions)')
    await chooseTarget(host, 'raw')
    expect(buttonNamed(host, 'Reset to built-in')).toBeDefined()
    await chooseTarget(host, 'fr')
    expect(buttonNamed(host, 'Reset to built-in')).toBeUndefined()
  })

  it('lets an admin reset the lone edition override and returns to whole-work controls', async () => {
    const fetchMock = vi.fn().mockResolvedValueOnce(
      new Response(
        JSON.stringify({
          cover: '/api/library/works/gotoubun-v01/cover?v=1',
          custom_cover: false,
        }),
        { status: 200 },
      ),
    )
    vi.stubGlobal('fetch', fetchMock)

    const w = work()
    const detail: Detail = {
      alignments: [],
      editions: [edition({ custom_cover: true })],
      book: false,
      custom_cover: true,
    }
    const host = mountPanel(w, stubState(w.slug, detail), ADMIN)
    const select = host.querySelector<HTMLSelectElement>('.cover-editor select')
    expect(select).not.toBeNull()
    expect([...select!.options].map((o) => o.text)).toEqual([
      'Whole work (all editions)',
      'Manga (RAW) (raw)',
    ])
    await chooseTarget(host, 'Manga (RAW) (raw)')
    expect(buttonNamed(host, 'Replace cover')).toBeDefined()
    expect(host.querySelector('.cover-editor .cover-note')).toBeNull()

    await press(buttonNamed(host, 'Reset to built-in')!)
    expect(fetchMock).toHaveBeenCalledExactlyOnceWith(
      '/api/library/works/gotoubun-v01/raw/cover',
      expect.objectContaining({ method: 'DELETE' }),
    )
    expect(host.querySelector('.cover-editor select')).toBeNull()
    expect(host.querySelector('.cover-editor .cover-note')).toBeNull()
    expect(buttonNamed(host, 'Replace cover')).toBeDefined()
    expect(buttonNamed(host, 'Reset to built-in')).toBeDefined()

    // If another admin adds an override, its return must not select it again.
    rerender(
      <FixturePanel
        who={ADMIN}
        state={stubState(w.slug, { ...detail })}
        work={w}
      />,
    )
    expect(
      host.querySelector<HTMLSelectElement>('.cover-editor select')
        ?.selectedOptions[0]?.text,
    ).toBe('Whole work (all editions)')
  })

  it('multi-edition admin shows target select, supports whole-work and edition upload/reset, and shows inheritance note', async () => {
    const fetchMock = vi
      .fn()
      .mockResolvedValueOnce(
        new Response(
          JSON.stringify({
            cover: '/api/library/works/gotoubun-v01/en/cover?v=2',
            custom_cover: true,
          }),
          { status: 200 },
        ),
      )
      .mockResolvedValueOnce(
        new Response(
          JSON.stringify({
            cover: '/api/library/works/gotoubun-v01/cover?v=1',
            custom_cover: false,
          }),
          { status: 200 },
        ),
      )
    vi.stubGlobal('fetch', fetchMock)

    const raw = edition({
      key: 'raw',
      label: 'Manga (RAW)',
      custom_cover: false,
    })
    const en = edition({ key: 'en', label: 'English', custom_cover: false })
    const w = work({ editions: [raw, en] })
    const forget = vi.fn()
    const detail: Detail = {
      alignments: [],
      editions: [raw, en],
      book: false,
      custom_cover: true,
    }

    const host = mountPanel(w, stubState(w.slug, detail, forget), ADMIN)
    const select = host.querySelector<HTMLSelectElement>('.cover-editor select')
    expect(select).not.toBeNull()
    expect([...select!.options].map((o) => o.text)).toEqual([
      'Whole work (all editions)',
      'Manga (RAW) (raw)',
      'English (en)',
    ])
    expect(buttonNamed(host, 'Replace cover')).toBeDefined()
    expect(buttonNamed(host, 'Reset to built-in')).toBeDefined()
    expect(host.querySelector('.cover-editor .cover-note')).toBeNull()

    await chooseTarget(host, /English/)
    expect(buttonNamed(host, 'Upload cover')).toBeDefined()
    expect(buttonNamed(host, 'Reset to built-in')).toBeUndefined()
    expect(
      host.querySelector('.cover-editor .cover-note')?.textContent,
    ).toMatch(/inherit/i)

    const file = new File(['jxl'], 'en.jxl', { type: '' })
    await pickFile(host, file)

    expect(fetchMock).toHaveBeenCalledTimes(1)
    const [putUrl, putInit] = fetchMock.mock.calls[0] as [string, RequestInit]
    expect(putUrl).toBe('/api/library/works/gotoubun-v01/en/cover')
    expect(putInit.method).toBe('PUT')
    expect(invalidateLibraryViews).toHaveBeenCalledTimes(1)
    expect(forget).toHaveBeenCalledWith(w.slug, 'en', true)
    expect(buttonNamed(host, 'Replace cover')).toBeDefined()
    expect(buttonNamed(host, 'Reset to built-in')).toBeDefined()
    expect(host.querySelector('.cover-editor .cover-note')).toBeNull()

    await press(buttonNamed(host, 'Reset to built-in')!)
    expect(fetchMock).toHaveBeenCalledTimes(2)
    const [delUrl, delInit] = fetchMock.mock.calls[1] as [string, RequestInit]
    expect(delUrl).toBe('/api/library/works/gotoubun-v01/en/cover')
    expect(delInit.method).toBe('DELETE')
    expect(invalidateLibraryViews).toHaveBeenCalledTimes(2)
    expect(forget).toHaveBeenCalledTimes(2)
    expect(buttonNamed(host, 'Upload cover')).toBeDefined()
    expect(buttonNamed(host, 'Reset to built-in')).toBeUndefined()
    expect(
      host.querySelector('.cover-editor .cover-note')?.textContent,
    ).toMatch(/inherit/i)
  })

  it('shows inline role="alert" on > 16 MiB upload and failed server upload/reset, and resets file input value', async () => {
    const fetchMock = vi
      .fn()
      .mockResolvedValueOnce(
        new Response(JSON.stringify({ error: 'corrupt image bytes' }), {
          status: 400,
          headers: { 'content-type': 'application/json' },
        }),
      )
      .mockResolvedValueOnce(
        new Response(JSON.stringify({ error: 'cannot reset right now' }), {
          status: 500,
          headers: { 'content-type': 'application/json' },
        }),
      )
    vi.stubGlobal('fetch', fetchMock)

    const w = work()
    const detail: Detail = {
      alignments: [],
      editions: [edition({ custom_cover: false })],
      book: true,
      custom_cover: true,
    }
    const host = mountPanel(w, stubState(w.slug, detail), ADMIN)

    const big = new File(['x'], 'huge.png', { type: 'image/png' })
    Object.defineProperty(big, 'size', {
      value: MAX_CUSTOM_COVER_BYTES + 1,
      configurable: true,
    })
    const input = await pickFile(host, big)
    expect(input.value).toBe('')
    expect(fetchMock).not.toHaveBeenCalled()
    expect(
      host.querySelector('.cover-editor [role="alert"]')?.textContent,
    ).toMatch(/16 MiB/)
    expect(invalidateLibraryViews).not.toHaveBeenCalled()

    await pickFile(host, new File(['bad'], 'bad.png', { type: 'image/png' }))
    expect(input.value).toBe('')
    expect(fetchMock).toHaveBeenCalledTimes(1)
    expect(
      host.querySelector('.cover-editor [role="alert"]')?.textContent,
    ).toBe('corrupt image bytes')
    expect(buttonNamed(host, 'Replace cover')?.disabled).toBe(false)

    await press(buttonNamed(host, 'Reset to built-in')!)
    expect(fetchMock).toHaveBeenCalledTimes(2)
    expect(
      host.querySelector('.cover-editor [role="alert"]')?.textContent,
    ).toBe('cannot reset right now')
    expect(buttonNamed(host, 'Reset to built-in')?.disabled).toBe(false)

    rerender(
      <FixturePanel
        who={ADMIN}
        state={stubState('other-work')}
        work={work({ slug: 'other-work', title: 'Other' })}
      />,
    )
    expect(host.querySelector('.cover-editor [role="alert"]')).toBeNull()
  })

  it('handles empty file selection, target switch clearing alert, equal label/key, and whole-work reset on multi-edition work', async () => {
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

    const raw = edition({ key: 'raw', label: 'raw', custom_cover: false })
    const en = edition({ key: 'en', label: 'English', custom_cover: false })
    const w = work({ editions: [raw, en] })
    const host = mountPanel(
      w,
      stubState(w.slug, {
        alignments: [],
        editions: [raw, en],
        book: false,
        custom_cover: true,
      }),
      ADMIN,
    )

    const select = host.querySelector<HTMLSelectElement>('.cover-editor select')
    expect([...select!.options].map((o) => o.text)).toEqual([
      'Whole work (all editions)',
      'raw',
      'English (en)',
    ])

    const input = host.querySelector<HTMLInputElement>(
      '.cover-editor input[type="file"]',
    )!
    Object.defineProperty(input, 'files', { value: [], configurable: true })
    await flush(() => {
      input.dispatchEvent(new Event('change', { bubbles: true }))
    })
    expect(fetchMock).not.toHaveBeenCalled()

    const big = new File(['x'], 'big.png', { type: 'image/png' })
    Object.defineProperty(big, 'size', {
      value: MAX_CUSTOM_COVER_BYTES + 1,
      configurable: true,
    })
    await pickFile(host, big)
    expect(host.querySelector('.cover-editor [role="alert"]')).not.toBeNull()

    await chooseTarget(host, 'raw')
    expect(host.querySelector('.cover-editor [role="alert"]')).toBeNull()

    await pickFile(host, new File(['a'], 'a.png', { type: 'image/png' }))
    await pickFile(host, new File(['b'], 'b.png', { type: 'image/png' }))
    expect(fetchMock).toHaveBeenCalledTimes(1)

    await act(async () => {
      uploadDeferred.resolve(
        new Response(
          JSON.stringify({
            cover: '/api/library/works/gotoubun-v01/raw/cover?v=1',
            custom_cover: true,
          }),
          { status: 200 },
        ),
      )
      await Promise.resolve()
      await Promise.resolve()
    })

    await chooseTarget(host, 'Whole work (all editions)')
    await press(buttonNamed(host, 'Reset to built-in')!)
    expect(fetchMock).toHaveBeenCalledTimes(2)
    expect(fetchMock.mock.calls[1]?.[0]).toBe(
      '/api/library/works/gotoubun-v01/cover',
    )
    expect((fetchMock.mock.calls[1][1] as RequestInit).method).toBe('DELETE')
    expect(buttonNamed(host, 'Upload cover')).toBeDefined()

    // Also covers reading edition custom_cover from work prop (both present and omitted) when detail is not loaded yet.
    const withPropEditions = work({
      slug: 'prop-only',
      editions: [
        edition({ key: 'raw', label: 'RAW' }),
        edition({ key: 'en', label: 'EN', custom_cover: true }),
      ],
    })
    rerender(
      <FixturePanel
        who={ADMIN}
        state={stubState('prop-only')}
        work={withPropEditions}
      />,
    )
    await chooseTarget(host, 'RAW (raw)')
    expect(buttonNamed(host, 'Upload cover')).toBeDefined()
    expect(buttonNamed(host, 'Reset to built-in')).toBeUndefined()
    await chooseTarget(host, 'EN (en)')
    expect(buttonNamed(host, 'Replace cover')).toBeDefined()
    expect(buttonNamed(host, 'Reset to built-in')).toBeDefined()
  })
})

describe('VolumePanel slimmed popover curation link', () => {
  function mountLive(w: library.WorkCard, who?: Me) {
    let panel!: PanelState
    function Harness() {
      panel = useVolumePanel({
        follow: () => undefined,
        page: 1,
        backTo: () => null,
      })
      return (
        <MemoryRouter>
          <GateContext.Provider
            value={who === undefined ? undefined : { who, signOut: () => {} }}
          >
            {panel.open === w.slug && <VolumePanel state={panel} work={w} />}
          </GateContext.Provider>
        </MemoryRouter>
      )
    }
    const host = mount(<Harness />)
    return { host, panel: () => panel }
  }

  beforeEach(() => {
    vi.clearAllMocks()
    vi.mocked(library.work).mockReset()
  })

  it('shows admins "Chapters & copies →" linking to /works/:slug when curation is true and renders no inline copy or split controls', async () => {
    const slug = 'gotoubun v01/extra'
    const w = work({ slug })
    vi.mocked(library.work).mockResolvedValueOnce({
      ...w,
      alignments: [],
      series: { id: 7, title: 'Go-Toubun' },
      curation: true,
    })

    const { host, panel } = mountLive(w, ADMIN)
    await flush(() => panel().reveal(w.slug))

    const group = host.querySelector('.tile-panel > .edition-group')
    expect(group).not.toBeNull()
    expect(group?.getAttribute('aria-label')).toBe('Editions')
    const link = group?.querySelector<HTMLAnchorElement>('a.curation-link')
    expect(link?.textContent).toBe('Chapters & copies →')
    expect(link?.getAttribute('href')).toBe(
      `/works/${encodeURIComponent(slug)}`,
    )
    expect(host.querySelector('.tile-panel .match-marks')).toBeNull()
    expect(host.querySelector('.tile-panel fieldset.copies')).toBeNull()
    expect(host.querySelector('.tile-panel input[type="radio"]')).toBeNull()
    expect(host.querySelector('.tile-panel button[name="split"]')).toBeNull()
    expect(
      host.querySelector('.tile-panel button[name="undo-split"]'),
    ).toBeNull()
  })

  it('hides the curation link when curation is omitted, false, loading, or failed', async () => {
    const w = work()
    const pending = deferred<library.WorkDetail>()
    vi.mocked(library.work)
      .mockReturnValueOnce(pending.promise)
      .mockResolvedValueOnce({
        ...w,
        alignments: [],
        series: null,
        curation: false,
      })
      .mockRejectedValueOnce(new Error('read failed'))

    const { host, panel } = mountLive(w, ADMIN)
    await flush(() => panel().reveal(w.slug))
    expect(host.querySelector('.tile-panel .edition-group')).not.toBeNull()
    expect(host.querySelector('.tile-panel a.curation-link')).toBeNull()

    await flush(() => pending.resolve({ ...w, alignments: [], series: null }))
    expect(host.querySelector('.tile-panel a.curation-link')).toBeNull()

    await flush(() => panel().forget(w.slug))
    expect(host.querySelector('.tile-panel a.curation-link')).toBeNull()

    await flush(() => panel().forget(w.slug))
    expect(host.querySelector('.tile-panel [role="alert"]')?.textContent).toBe(
      'read failed',
    )
    expect(host.querySelector('.tile-panel a.curation-link')).toBeNull()
  })

  it('hides the curation link and edition group from readers and unauthenticated viewers even when curation is true', async () => {
    const w = work()
    vi.mocked(library.work).mockResolvedValue({
      ...w,
      alignments: [],
      series: null,
      curation: true,
    })

    for (const who of [READER, undefined]) {
      const { host, panel } = mountLive(w, who)
      await flush(() => panel().reveal(w.slug))
      expect(host.querySelector('.tile-panel .alignment-panel')).not.toBeNull()
      expect(host.querySelector('.tile-panel .edition-group')).toBeNull()
      expect(host.querySelector('.tile-panel a.curation-link')).toBeNull()
      expect(host.querySelector('.tile-panel input[type="radio"]')).toBeNull()
      expect(host.querySelector('.tile-panel button[name="split"]')).toBeNull()
    }
  })
})

describe('the focus of a panel that goes with its tile', () => {
  it('stays where another part of the page took it as the tile went', async () => {
    const w = work()
    vi.mocked(library.work).mockResolvedValue({
      ...w,
      alignments: [],
      series: null,
    })
    function Taker() {
      const box = useRef<HTMLInputElement>(null)
      useLayoutEffect(() => {
        box.current?.focus()
      }, [])
      return <input ref={box} />
    }
    function Page({ gone }: { gone: boolean }) {
      const state = useVolumePanel({
        follow: () => undefined,
        page: 1,
        backTo: (tile) => tile.querySelector('button'),
      })
      return (
        <main>
          <ul>
            {!gone && (
              <li ref={state.tile}>
                <button type="button" onClick={() => state.reveal(w.slug)}>
                  open
                </button>
                {state.open === w.slug && (
                  <VolumePanel state={state} work={w} />
                )}
              </li>
            )}
            <li>
              <button type="button">next</button>
            </li>
          </ul>
          {gone && <Taker />}
        </main>
      )
    }
    const host = mount(<Page gone={false} />)
    const opener = host.querySelector('button')
    if (opener === null) throw new Error('no opener')
    await press(opener)
    const mark = host.querySelector<HTMLButtonElement>('.volume-marks button')
    mark?.focus()
    // The fixture tells: focus in the panel.
    expect(document.activeElement?.textContent).toBe('Mark as read')
    rerender(<Page gone={true} />)
    expect(document.activeElement).toBe(host.querySelector('input'))
  })
})
