import {
  act,
  type ReactNode,
  StrictMode,
  useLayoutEffect,
  useState,
} from 'react'
import {
  Link,
  MemoryRouter,
  Route,
  Router,
  Routes,
  useLocation,
  useNavigate,
} from 'react-router'
import { afterEach, describe, expect, it, vi } from 'vitest'
import type { Me } from '../src/api'
import {
  BENEATH_ADDRESS,
  CAME_FROM,
  forgetBack,
  useBackTracker,
} from '../src/back'
import { CopyPageInspector } from '../src/CopyPageInspector'
import { GateContext } from '../src/gate'
import {
  invalidateLibraryViews,
  seriesRead,
  workCurationRead,
} from '../src/pageReads'
import {
  entryOf,
  type PreparedReads,
  type Read,
  seedReads,
  writeRead,
} from '../src/reads'
import { DocumentReads } from '../src/usePage'
import type {
  ChapterLine,
  EditionCuration,
  VolumeCopyCard,
  WorkCuration as WorkCurationData,
} from '../src/workCuration'
import { WorkCuration } from '../src/WorkCuration.tsx'
import { withoutAct } from './support/act'
import { deferred, flush, land } from './support/async'
import { holdOf } from './support/held'
import { mount, rerender, unmount } from './support/mount'
import { holdTheClock, pass, WAIT_DRAWN_AFTER_MS } from './support/wait'

const SHA_A = 'a'.repeat(64)
const SHA_B = 'b'.repeat(64)
const SHA_C = 'c'.repeat(64)
const SHA_D = 'd'.repeat(64)
const SHA_E = 'e'.repeat(64)
const SHA_F = 'f'.repeat(64)

const makeCopy = (
  over: Partial<VolumeCopyCard> & Pick<VolumeCopyCard, 'sha256' | 'path'>,
): VolumeCopyCard => ({
  pages: 180,
  height: 1600,
  shown: false,
  shown_by: null,
  chapter: false,
  how: 'name',
  pair: null,
  placed: null,
  picked: false,
  can_pick: true,
  chapter_label: null,
  placement: null,
  can_split: false,
  split_pair_id: null,
  can_undo_hand: false,
  hand_sha256: null,
  ...over,
})

const makeChapter = (
  over: Partial<ChapterLine> &
    Pick<ChapterLine, 'sha256' | 'path' | 'chapter_label'>,
): ChapterLine => ({
  pages: 20,
  start_page: 0,
  height: 1400,
  picked: false,
  shown_by: null,
  placement: null,
  can_split: false,
  split_pair_id: null,
  can_undo_hand: false,
  hand_sha256: null,
  spares: [],
  ...over,
})

const baseCuration = (
  over: Partial<WorkCurationData> = {},
): WorkCurationData => ({
  slug: 'frieren-v01',
  title: 'Frieren v01',
  volume: 1,
  volume_end: null,
  chapter_entry: false,
  between_volume: null,
  between_side: null,
  between_order: null,
  between_extra: false,
  between_end: null,
  series: { id: 3, title: 'Frieren' },
  editions: [],
  kept_apart: [],
  target_volumes: [],
  ...over,
})

function setInputValue(input: HTMLInputElement, value: string) {
  const setter = Object.getOwnPropertyDescriptor(
    HTMLInputElement.prototype,
    'value',
  )?.set
  setter?.call(input, value)
  input.dispatchEvent(new Event('input', { bubbles: true }))
}

function optionTexts(root: ParentNode): string[] {
  return [...root.querySelectorAll('[role="option"]')].map(
    (el) => el.textContent ?? '',
  )
}

function chooseTargetOption(root: ParentNode, text: string) {
  const opt = [...root.querySelectorAll<HTMLElement>('[role="option"]')].find(
    (el) => el.textContent === text,
  )
  if (opt === undefined) {
    throw new Error(`missing target option ${JSON.stringify(text)}`)
  }
  opt.click()
}

function pressKey(el: Element, key: string) {
  el.dispatchEvent(
    new KeyboardEvent('keydown', { key, bubbles: true, cancelable: true }),
  )
}

const jsonResponse = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { 'content-type': 'application/json' },
  })

function mountWork(
  path = '/works/frieren-v01',
  seeded?: { reads: PreparedReads; list: Read<unknown>[] },
  captureLocation?: (loc: {
    pathname: string
    search: string
    state: unknown
  }) => void,
  account?: Me,
) {
  if (seeded !== undefined) {
    seedReads(seeded.reads, seeded.list)
  }
  function ReaderLanding() {
    const loc = useLocation()
    captureLocation?.({
      pathname: loc.pathname,
      search: loc.search,
      state: loc.state,
    })
    return (
      <div data-testid="reader-route">
        {loc.pathname}
        {loc.search}
      </div>
    )
  }

  const wrapGate = (node: ReactNode) =>
    account === undefined ? (
      node
    ) : (
      <GateContext value={{ who: account, signOut: () => {} }}>
        {node}
      </GateContext>
    )

  return mount(
    wrapGate(
      <MemoryRouter initialEntries={[path]}>
        <DocumentReads value={seeded?.reads}>
          <Routes>
            <Route path="/works/:slug" element={<WorkCuration />} />
            <Route path="/read/:work" element={<ReaderLanding />} />
          </Routes>
        </DocumentReads>
      </MemoryRouter>,
    ),
  )
}

function seedFor(data: WorkCurationData) {
  const read = workCurationRead(data.slug)
  const reads: PreparedReads = new Map([
    [read.address, { answer: data, stale: false, failure: undefined }],
  ])
  return { reads, list: [read] }
}

function need<T extends Element = HTMLElement>(
  host: ParentNode,
  selector: string,
): T {
  const el = host.querySelector<T>(selector)
  if (el === null) throw new Error(`Missing element ${selector}`)
  return el
}

afterEach(() => {
  vi.useRealTimers()
  vi.unstubAllGlobals()
  vi.restoreAllMocks()
  window.history.replaceState(null, '')
  forgetBack()
})

describe('WorkCuration screen', () => {
  it('paints immediately from DocumentReads without Loading flash or duplicate fetch, and shows Load error + Retry otherwise', async () => {
    const seeded = baseCuration({
      editions: [
        {
          key: 'raw',
          label: 'Raw',
          is_chapter_edition: true,
          matched: null,
          set: null,
          automatic: null,
          chapters: [
            makeChapter({
              sha256: SHA_A,
              path: '/srv/manga/Frieren/ch001.cbz',
              chapter_label: 'Chapter 1',
              pages: 22,
              start_page: 0,
            }),
          ],
        },
      ],
    })
    const requests = vi.fn(async () => jsonResponse(seeded))
    vi.stubGlobal('fetch', requests)

    const host = mountWork('/works/frieren-v01', seedFor(seeded))
    expect(host.querySelector('.loading')).toBeNull()
    expect(host.querySelector('h1')?.textContent).toBe('Volume 1')
    expect(host.textContent).toContain('Chapter 1')
    expect(requests).not.toHaveBeenCalled()

    // Without DocumentReads, fetch error shows [role="alert"] and Retry recovers.
    let fail = true
    vi.stubGlobal(
      'fetch',
      vi.fn(async () =>
        fail
          ? new Response('server error', { status: 500 })
          : jsonResponse(baseCuration({ slug: 'uncached-v01', volume: 2 })),
      ),
    )
    const uncached = mountWork('/works/uncached-v01')
    await land()
    expect(uncached.querySelector('[role="alert"]')?.textContent).toBe(
      'server error',
    )
    fail = false
    await flush(() =>
      need<HTMLButtonElement>(uncached, '.work-curation-error button').click(),
    )
    await land()
    expect(uncached.querySelector('h1')?.textContent).toBe('Volume 2')
  })

  it('links chapters and editions to the comic reader with CAME_FROM and BENEATH_ADDRESS state', async () => {
    const data = baseCuration({
      editions: [
        {
          key: 'en',
          label: 'English',
          is_chapter_edition: false,
          matched: null,
          set: null,
          automatic: SHA_A,
          copies: [
            makeCopy({ sha256: SHA_A, path: '/srv/en/v01.cbz', shown: true }),
          ],
        },
        {
          key: 'raw',
          label: 'Raw',
          is_chapter_edition: true,
          matched: null,
          set: null,
          automatic: null,
          chapters: [
            makeChapter({
              sha256: SHA_B,
              path: '/srv/raw/ch001.cbz',
              chapter_label: 'Chapter 1',
              pages: 18,
              start_page: 0,
            }),
            makeChapter({
              sha256: SHA_C,
              path: '/srv/raw/ch002.cbz',
              chapter_label: 'Chapter 2',
              pages: 20,
              start_page: 18,
            }),
          ],
        },
        {
          key: 'en-ch',
          label: 'English',
          is_chapter_edition: true,
          matched: null,
          set: null,
          automatic: null,
          chapters: [
            makeChapter({
              sha256: SHA_D,
              path: '/srv/en-ch/ch001.cbz',
              chapter_label: 'Chapter 1',
              pages: 19,
              start_page: 0,
            }),
          ],
        },
        {
          key: 'empty-ch',
          label: 'Empty',
          is_chapter_edition: true,
          matched: null,
          set: null,
          automatic: null,
          chapters: [],
        },
      ],
    })
    let landed: { pathname: string; search: string; state: unknown } | undefined
    const host = mountWork('/works/frieren-v01', seedFor(data), (loc) => {
      landed = loc
    })

    const volLink = need<HTMLAnchorElement>(
      host,
      '.volume-edition[data-edition="en"] a.read-link',
    )
    expect(volLink.getAttribute('href')).toBe('/read/frieren-v01?edition=en')

    const chHeadLink = need<HTMLAnchorElement>(
      host,
      '.chapter-edition[data-edition="raw"] .chapter-edition-head a.read-link',
    )
    expect(chHeadLink.getAttribute('href')).toBe(
      '/read/frieren-v01?edition=raw',
    )

    expect(
      host.querySelector(
        '.chapter-edition[data-edition="empty-ch"] a.read-link',
      ),
    ).toBeNull()

    // Multi-edition chapter rows include the edition key in their Read aria-label.
    const rawCh1Link = need<HTMLAnchorElement>(
      host,
      'a.read-link[aria-label="Read Chapter 1 (raw)"]',
    )
    expect(rawCh1Link.getAttribute('href')).toBe(
      '/read/frieren-v01?edition=raw&page=0',
    )
    const enCh1Link = need<HTMLAnchorElement>(
      host,
      'a.read-link[aria-label="Read Chapter 1 (en-ch)"]',
    )
    expect(enCh1Link.getAttribute('href')).toBe(
      '/read/frieren-v01?edition=en-ch&page=0',
    )

    const ch2Link = need<HTMLAnchorElement>(
      host,
      'a.read-link[aria-label="Read Chapter 2 (raw)"]',
    )
    expect(ch2Link.getAttribute('href')).toBe(
      '/read/frieren-v01?edition=raw&page=18',
    )

    await flush(() => ch2Link.click())
    expect(landed).toEqual({
      pathname: '/read/frieren-v01',
      search: '?edition=raw&page=18',
      state: {
        [CAME_FROM]: '/works/frieren-v01',
        [BENEATH_ADDRESS]: '/works/frieren-v01',
      },
    })

    // Single chapter edition omits the edition key from chapter-row Read aria-labels.
    unmount(host)
    const singleData = baseCuration({
      editions: [
        {
          key: 'raw',
          label: 'Raw',
          is_chapter_edition: true,
          matched: null,
          set: null,
          automatic: null,
          chapters: [
            makeChapter({
              sha256: SHA_B,
              path: '/srv/raw/ch001.cbz',
              chapter_label: 'Chapter 1',
              pages: 18,
              start_page: 0,
            }),
          ],
        },
      ],
    })
    const singleHost = mountWork('/works/frieren-v01', seedFor(singleData))
    expect(
      need<HTMLAnchorElement>(
        singleHost,
        'a.read-link[aria-label="Read Chapter 1"]',
      ).getAttribute('href'),
    ).toBe('/read/frieren-v01?edition=raw&page=0')
    expect(
      singleHost.querySelector(
        'a.read-link[aria-label="Read Chapter 1 (raw)"]',
      ),
    ).toBeNull()
  })

  it('opens CopyPageInspector from any thumbnail (chapter, chapter spare, volume copy, volume spare, copy set), navigates pages, and restores focus on close', async () => {
    const data = baseCuration({
      editions: [
        {
          key: 'en',
          label: 'English',
          is_chapter_edition: false,
          matched: null,
          set: {
            key: 'en',
            sha256: SHA_D,
            picked: false,
            chapter: false,
            path: '/srv/sets/z-set.cbz',
            pages: 8,
            height: 1500,
            how: 'name',
            pair: null,
          },
          automatic: SHA_A,
          copies: [
            makeCopy({
              sha256: SHA_A,
              path: '/srv/vol/shown.cbz',
              pages: 6,
              shown: true,
            }),
            makeCopy({
              sha256: SHA_B,
              path: '/srv/vol/spare.cbz',
              pages: 5,
              shown: false,
            }),
          ],
        },
        {
          key: 'en (2)',
          label: 'English (2)',
          is_chapter_edition: false,
          matched: null,
          set: {
            key: 'en',
            sha256: SHA_E,
            picked: false,
            chapter: false,
            path: '/srv/sets/a-set.cbz',
            pages: 7,
            height: 1500,
            how: 'content',
            pair: { id: 9, score: 0.96, accepted: false },
          },
          automatic: null,
        },
        {
          key: 'raw',
          label: 'Raw',
          is_chapter_edition: true,
          matched: null,
          set: null,
          automatic: null,
          chapters: [
            makeChapter({
              sha256: SHA_C,
              path: '/srv/raw/ch001.cbz',
              chapter_label: 'Chapter 1',
              pages: 4,
              start_page: 0,
              spares: [
                {
                  sha256: SHA_F,
                  path: '/srv/raw/ch001-alt.cbz',
                  pages: 3,
                  height: 1400,
                  how: 'name',
                  pair: null,
                  placed: null,
                  picked: false,
                  can_pick: false,
                },
              ],
            }),
          ],
        },
      ],
    })
    const host = mountWork('/works/frieren-v01', seedFor(data))

    const cases = [
      { path: '/srv/vol/shown.cbz', sha: SHA_A, pages: 6 },
      { path: '/srv/vol/spare.cbz', sha: SHA_B, pages: 5 },
      { path: '/srv/sets/a-set.cbz', sha: SHA_E, pages: 7 },
      { path: '/srv/raw/ch001.cbz', sha: SHA_C, pages: 4 },
      { path: '/srv/raw/ch001-alt.cbz', sha: SHA_F, pages: 3 },
    ]
    for (const item of cases) {
      const trigger = need<HTMLButtonElement>(
        host,
        `button.copy-thumb-button[aria-label="Inspect pages of ${item.path}"]`,
      )
      act(() => trigger.focus())
      await flush(() => trigger.click())
      const dialog = need<HTMLElement>(
        host,
        '[role="dialog"][aria-modal="true"]',
      )
      expect(dialog.querySelector('.copy-inspector-counter')?.textContent).toBe(
        `Page 1 of ${item.pages}`,
      )
      expect(
        dialog
          .querySelector<HTMLImageElement>('img.copy-inspector-image')
          ?.getAttribute('src'),
      ).toBe(`/api/library/copies/${item.sha}/pages/0?width=1200`)
      const stripThumbs = [
        ...dialog.querySelectorAll<HTMLButtonElement>('.copy-inspector-thumb'),
      ]
      expect(stripThumbs).toHaveLength(item.pages)
      expect(stripThumbs[0].querySelector('img')?.getAttribute('src')).toBe(
        `/api/library/copies/${item.sha}/pages/0?width=200`,
      )
      expect(stripThumbs[0].querySelector('img')?.getAttribute('loading')).toBe(
        'lazy',
      )

      // Test ArrowRight / Next button / strip click / ArrowLeft on chapter item.
      if (item.sha === SHA_C) {
        const prevBtn = need<HTMLButtonElement>(
          dialog,
          'button[aria-label="Previous page"]',
        )
        const nextBtn = need<HTMLButtonElement>(
          dialog,
          'button[aria-label="Next page"]',
        )
        expect(prevBtn.disabled).toBe(true)

        await flush(() => nextBtn.click())
        expect(
          dialog.querySelector('.copy-inspector-counter')?.textContent,
        ).toBe('Page 2 of 4')
        expect(
          dialog.querySelector('img.copy-inspector-image')?.getAttribute('src'),
        ).toBe(`/api/library/copies/${item.sha}/pages/1?width=1200`)

        await flush(() => stripThumbs[3].click())
        expect(
          dialog.querySelector('.copy-inspector-counter')?.textContent,
        ).toBe('Page 4 of 4')
        expect(nextBtn.disabled).toBe(true)
        expect(stripThumbs[3].getAttribute('aria-current')).toBe('page')

        await act(async () => {
          document.dispatchEvent(
            new KeyboardEvent('keydown', { key: 'ArrowLeft', bubbles: true }),
          )
        })
        expect(
          dialog.querySelector('.copy-inspector-counter')?.textContent,
        ).toBe('Page 3 of 4')

        // Tab wraps cleanly within the modal.
        await flush(() => nextBtn.focus())
        const lastThumb = stripThumbs[stripThumbs.length - 1]
        await flush(() => lastThumb.focus())
        const tabForward = new KeyboardEvent('keydown', {
          key: 'Tab',
          bubbles: true,
          cancelable: true,
        })
        await act(async () => {
          document.dispatchEvent(tabForward)
        })
        expect(tabForward.defaultPrevented).toBe(true)
        expect(document.activeElement).toBe(
          need(dialog, 'button[aria-label="Close"]'),
        )
      }

      if (item.sha === SHA_B) {
        // Backdrop pointerdown + click closes modal.
        const backdrop = need<HTMLElement>(host, '.copy-inspector-backdrop')
        await flush(() => {
          backdrop.dispatchEvent(
            new PointerEvent('pointerdown', { bubbles: true }),
          )
          backdrop.click()
        })
      } else {
        await act(async () => {
          document.dispatchEvent(
            new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }),
          )
        })
      }
      expect(host.querySelector('[role="dialog"]')).toBeNull()
      expect(document.activeElement).toBe(trigger)
    }
  })

  it('keeps deterministic copy ordering and DOM node identity across volume, set, and chapter picks, omitting duplicate chapter summary paths', async () => {
    let current: WorkCurationData = baseCuration({
      editions: [
        {
          key: 'en',
          label: 'English',
          is_chapter_edition: false,
          matched: null,
          set: null,
          automatic: SHA_C,
          copies: [
            makeCopy({ sha256: SHA_C, path: '/srv/en/v1-z.cbz', shown: true }),
            makeCopy({
              sha256: SHA_B,
              path: '/srv/en/v1-10.cbz',
              shown: false,
            }),
            makeCopy({ sha256: SHA_A, path: '/srv/en/v1-2.cbz', shown: false }),
          ],
        },
        {
          key: 'raw',
          label: 'Raw',
          is_chapter_edition: true,
          matched: null,
          set: null,
          automatic: null,
          chapters: [
            makeChapter({
              sha256: SHA_D,
              path: '/srv/raw/zzz-long-group-ch001.cbz',
              chapter_label: 'Chapter 1',
              pages: 20,
              start_page: 0,
              spares: [
                {
                  sha256: SHA_E,
                  path: '/srv/raw/aaa-ch001.cbz',
                  pages: 20,
                  height: 1450,
                  how: 'name',
                  pair: null,
                  placed: null,
                  picked: false,
                  can_pick: true,
                },
              ],
            }),
            makeChapter({
              sha256: SHA_F,
              path: '/srv/raw/single-copy-ch002.cbz',
              chapter_label: 'Chapter 2',
              pages: 18,
              start_page: 20,
              spares: [],
            }),
          ],
        },
      ],
    })

    const fetchMock = vi.fn(
      async (input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input)
        if (url === '/api/library/works/frieren-v01/curation') {
          return jsonResponse(current)
        }
        if (
          url === `/api/library/copies/${SHA_B}/pick` &&
          init?.method === 'POST'
        ) {
          current = {
            ...current,
            editions: current.editions.map((e) =>
              e.key === 'en'
                ? {
                    ...e,
                    copies: [
                      makeCopy({
                        sha256: SHA_B,
                        path: '/srv/en/v1-10.cbz',
                        shown: true,
                        picked: true,
                      }),
                      makeCopy({
                        sha256: SHA_C,
                        path: '/srv/en/v1-z.cbz',
                        shown: false,
                        picked: false,
                      }),
                      makeCopy({
                        sha256: SHA_A,
                        path: '/srv/en/v1-2.cbz',
                        shown: false,
                        picked: false,
                      }),
                    ],
                  }
                : e,
            ),
          }
          return jsonResponse({ derive: {} })
        }
        if (
          url === `/api/library/copies/${SHA_E}/pick` &&
          init?.method === 'POST'
        ) {
          current = {
            ...current,
            editions: current.editions.map((e) =>
              e.key === 'raw' && e.chapters
                ? {
                    ...e,
                    chapters: [
                      makeChapter({
                        sha256: SHA_E,
                        path: '/srv/raw/aaa-ch001.cbz',
                        chapter_label: 'Chapter 1',
                        pages: 20,
                        start_page: 0,
                        picked: true,
                        shown_by: 'pick',
                        spares: [
                          {
                            sha256: SHA_D,
                            path: '/srv/raw/zzz-long-group-ch001.cbz',
                            pages: 20,
                            height: 1400,
                            how: 'name',
                            pair: null,
                            placed: null,
                            picked: false,
                            can_pick: true,
                          },
                        ],
                      }),
                      e.chapters[1],
                    ],
                  }
                : e,
            ),
          }
          return jsonResponse({ derive: {} })
        }
        return new Response(null, { status: 404 })
      },
    )
    vi.stubGlobal('fetch', fetchMock)

    const host = mountWork('/works/frieren-v01')
    await land()

    const volumeRowsBefore = [
      ...host.querySelectorAll('.volume-edition[data-edition="en"] li.copy'),
    ]
    expect(
      volumeRowsBefore.map((li) => li.querySelector('.copy-path')?.textContent),
    ).toEqual(['/srv/en/v1-2.cbz', '/srv/en/v1-10.cbz', '/srv/en/v1-z.cbz'])

    // Distinct pickable chapter group omits duplicate .chapter-path in .chapter-summary;
    // single-copy chapter row renders clamped .chapter-path with title.
    const chapterRowsBefore = [...host.querySelectorAll('li.chapter-row')]
    expect(
      chapterRowsBefore[0].querySelector('.chapter-summary .chapter-path'),
    ).toBeNull()
    const singlePath = chapterRowsBefore[1].querySelector(
      '.chapter-summary .chapter-path',
    )
    expect(singlePath?.getAttribute('title')).toBe(
      '/srv/raw/single-copy-ch002.cbz',
    )

    const chRadioLabelsBefore = [
      ...chapterRowsBefore[0].querySelectorAll('.chapter-copies .copy-path'),
    ].map((el) => el.textContent)
    expect(chRadioLabelsBefore).toEqual([
      '/srv/raw/aaa-ch001.cbz',
      '/srv/raw/zzz-long-group-ch001.cbz',
    ])

    // Click the second radio in volume copies -> checks in place with identical order & DOM nodes.
    const volRadio2 = need<HTMLInputElement>(
      host,
      `input[data-choice="copies:en:${SHA_B}"]`,
    )
    await flush(() => volRadio2.click())
    await land()

    const volumeRowsAfter = [
      ...host.querySelectorAll('.volume-edition[data-edition="en"] li.copy'),
    ]
    expect(volumeRowsAfter).toEqual(volumeRowsBefore)
    expect(
      need<HTMLInputElement>(host, `input[data-choice="copies:en:${SHA_B}"]`)
        .checked,
    ).toBe(true)

    // Click the first spare radio in chapter 1 -> checks in place, keeps exact li.chapter-row & order!
    const chRadio1 = need<HTMLInputElement>(
      chapterRowsBefore[0],
      `input[type="radio"][value="${SHA_E}"]`,
    )
    await flush(() => chRadio1.click())
    await land()

    const chapterRowsAfter = [...host.querySelectorAll('li.chapter-row')]
    expect(chapterRowsAfter[0]).toBe(chapterRowsBefore[0])
    expect(
      [
        ...chapterRowsAfter[0].querySelectorAll('.chapter-copies .copy-path'),
      ].map((el) => el.textContent),
    ).toEqual(chRadioLabelsBefore)
    expect(
      chapterRowsAfter[0].querySelector('.chapter-summary .chapter-path'),
    ).toBeNull()
  })

  it('keeps pickers/confirms open atomically across mutation and refresh, and preserves chapter DOM identity below removed rows', async () => {
    const ed: EditionCuration = {
      key: 'raw',
      label: 'Raw',
      is_chapter_edition: true,
      matched: null,
      set: null,
      automatic: null,
      chapters: [
        makeChapter({
          sha256: SHA_B,
          path: '/srv/raw/ch001.cbz',
          chapter_label: 'Chapter 1',
          pages: 20,
          start_page: 0,
        }),
        makeChapter({
          sha256: SHA_C,
          path: '/srv/raw/ch002.cbz',
          chapter_label: 'Chapter 2',
          pages: 22,
          start_page: 20,
        }),
      ],
    }
    const initial = baseCuration({
      chapter_entry: true,
      volume: null,
      editions: [ed],
      target_volumes: [
        {
          series: 'Frieren',
          series_label: 'Frieren',
          volume: 1,
          title: 'Frieren v01',
          slug: 'frieren-v01',
          same_series: true,
        },
      ],
    })
    const afterPlace = baseCuration({
      ...initial,
      editions: [{ ...ed, chapters: [ed.chapters![1]] }],
    })

    const putDeferred = deferred<Response>()
    const refreshDeferred = deferred<Response>()
    let curationCalls = 0
    vi.stubGlobal(
      'fetch',
      vi.fn((input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input)
        if (url === '/api/library/works/frieren-v01/curation') {
          curationCalls += 1
          return curationCalls === 1
            ? Promise.resolve(jsonResponse(initial))
            : refreshDeferred.promise
        }
        if (
          url === `/api/library/chapters/${SHA_B}/placement` &&
          init?.method === 'PUT'
        ) {
          return putDeferred.promise
        }
        return Promise.resolve(new Response(null, { status: 404 }))
      }),
    )

    const host = mountWork('/works/frieren-v01')
    await land()
    holdTheClock()

    const chapter2Before = host.querySelectorAll('li.chapter-row')[1]
    await flush(() =>
      need<HTMLButtonElement>(host, 'button[name="put-in-volume"]').click(),
    )
    const combobox = need<HTMLInputElement>(
      host,
      '.placement-picker input[role="combobox"]',
    )
    await flush(() => chooseTargetOption(host, 'v01 — Frieren v01'))
    await flush(() =>
      need<HTMLButtonElement>(host, 'button[name="confirm-placement"]').click(),
    )

    // Both mutation and refresh are out: picker stays open without Loading flash,
    // and held/disabled wait states stay clear until WAIT_DRAWN_AFTER_MS elapses.
    expect(host.querySelector('.placement-picker')).not.toBeNull()
    expect(combobox.disabled).toBe(false)
    expect(host.querySelector('.loading')).toBeNull()

    pass(WAIT_DRAWN_AFTER_MS)
    expect(
      need<HTMLInputElement>(host, '.placement-picker input[role="combobox"]')
        .disabled,
    ).toBe(true)

    // Resolve PUT; GET curation is STILL in flight -> picker STILL visible, no Loading flash!
    await flush(() => putDeferred.resolve(jsonResponse({ derive: {} })))
    expect(host.querySelector('.placement-picker')).not.toBeNull()
    expect(host.querySelector('.loading')).toBeNull()

    // Resolve GET refresh -> picker closes synchronously with Chapter 1 removed
    // and Chapter 2 keeping exact DOM node identity.
    await flush(() => refreshDeferred.resolve(jsonResponse(afterPlace)))
    expect(host.querySelector('.placement-picker')).toBeNull()
    expect(host.querySelector('.loading')).toBeNull()
    const rowsAfter = [...host.querySelectorAll('li.chapter-row')]
    expect(rowsAfter).toHaveLength(1)
    expect(rowsAfter[0]).toBe(chapter2Before)
  })

  it('orders each_copy_an_edition sets deterministically and keeps Split confirm open across refresh plus renders dismissible Refusal alerts', async () => {
    const initial = baseCuration({
      editions: [
        {
          key: 'en',
          label: 'English',
          is_chapter_edition: false,
          matched: { id: 42, score: 0.96, accepted: false },
          set: {
            key: 'en',
            sha256: SHA_A,
            picked: false,
            chapter: false,
            path: '/srv/sets/z-second.cbz',
            pages: 120,
            height: 1500,
            how: 'content',
            pair: { id: 42, score: 0.96, accepted: false },
          },
          automatic: SHA_A,
        },
        {
          key: 'en (2)',
          label: 'English (2)',
          is_chapter_edition: false,
          matched: null,
          set: {
            key: 'en',
            sha256: SHA_B,
            picked: false,
            chapter: false,
            path: '/srv/sets/a-first.cbz',
            pages: 95,
            height: 1450,
            how: 'name',
            pair: null,
          },
          automatic: null,
        },
      ],
    })

    const splitDeferred = deferred<Response>()
    const refreshDeferred = deferred<Response>()
    let failNext = false
    vi.stubGlobal(
      'fetch',
      vi.fn((input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input)
        if (url === '/api/library/works/frieren-v01/curation') {
          return refreshDeferred.promise
        }
        if (
          url === '/api/library/matches/42/split' &&
          init?.method === 'POST'
        ) {
          if (failNext) {
            return Promise.resolve(
              jsonResponse({ error: 'scan running right now' }, 409),
            )
          }
          return splitDeferred.promise
        }
        return Promise.resolve(new Response(null, { status: 404 }))
      }),
    )

    const host = mountWork('/works/frieren-v01', seedFor(initial))

    // Sets render deterministically (a-first before z-second), regardless of plain s.key first.
    const setFieldset = [...host.querySelectorAll('fieldset')].find((fs) =>
      fs.textContent?.includes('each an edition of its own'),
    )!
    expect(
      [...setFieldset.querySelectorAll('.copy-path')].map((p) => p.textContent),
    ).toEqual(['/srv/sets/a-first.cbz', '/srv/sets/z-second.cbz'])

    // Open Split… confirm, trigger refusal first -> alert shows & is dismissible.
    await flush(() =>
      need<HTMLButtonElement>(host, 'button[name="split"]').click(),
    )
    failNext = true
    await flush(() =>
      need<HTMLButtonElement>(host, 'button[name="confirm-split"]').click(),
    )
    await land()
    const alert = need<HTMLElement>(host, '[role="alert"]')
    expect(alert.textContent).toContain('scan running right now')
    await flush(() => alert.click())
    expect(host.querySelector('[role="alert"]')).toBeNull()

    // Succeed Split…: stays open across mutation + refresh, then closes atomically.
    failNext = false
    await flush(() =>
      need<HTMLButtonElement>(host, 'button[name="confirm-split"]').click(),
    )
    expect(host.querySelector('.split-confirm')).not.toBeNull()
    await flush(() => splitDeferred.resolve(jsonResponse({ split: [42] })))
    expect(host.querySelector('.split-confirm')).not.toBeNull()
    await flush(() =>
      refreshDeferred.resolve(
        jsonResponse({
          ...initial,
          editions: [],
          kept_apart: [
            {
              kind: 'volume',
              id: 42,
              split: 1,
              series: 'Frieren',
              volume: 2,
              volume_end: null,
              slug: 'frieren-v02',
            },
          ],
        }),
      ),
    )
    expect(host.querySelector('.split-confirm')).toBeNull()
    expect(host.textContent).toContain('Kept apart')
  })

  it('shows an explicit retryable alert when CopyPageInspector image loading fails while keeping navigation usable', async () => {
    const data = baseCuration({
      editions: [
        {
          key: 'en',
          label: 'English',
          is_chapter_edition: false,
          matched: null,
          set: {
            key: 'en',
            sha256: SHA_A,
            picked: false,
            chapter: false,
            path: '/srv/sets/v01.cbz',
            pages: 5,
            height: 1500,
            how: 'name',
            pair: null,
          },
          automatic: SHA_A,
        },
        {
          key: 'en (2)',
          label: 'English (2)',
          is_chapter_edition: false,
          matched: null,
          set: {
            key: 'en',
            sha256: SHA_B,
            picked: false,
            chapter: false,
            path: '/srv/sets/v01-alt.cbz',
            pages: 6,
            height: 1500,
            how: 'name',
            pair: null,
          },
          automatic: null,
        },
      ],
    })
    const host = mountWork('/works/frieren-v01', seedFor(data))

    const trigger = need<HTMLButtonElement>(
      host,
      'button.copy-thumb-button[aria-label="Inspect pages of /srv/sets/v01.cbz"]',
    )
    await flush(() => trigger.click())
    const dialog = need<HTMLElement>(host, '[role="dialog"][aria-modal="true"]')
    expect(dialog.querySelector('.copy-inspector-counter')?.textContent).toBe(
      'Page 1 of 5',
    )

    const imgPage1 = need<HTMLImageElement>(dialog, 'img.copy-inspector-image')
    await flush(() => imgPage1.dispatchEvent(new Event('error')))

    const errorBox = need<HTMLElement>(
      dialog,
      '.copy-inspector-error[role="alert"]',
    )
    expect(errorBox.textContent).toContain('Could not load page 1.')
    expect(dialog.querySelector('img.copy-inspector-image')).toBeNull()

    // Navigation and context strip remain usable even while current page failed.
    const nextBtn = need<HTMLButtonElement>(
      dialog,
      'button[aria-label="Next page"]',
    )
    expect(nextBtn.disabled).toBe(false)
    await flush(() => nextBtn.click())
    expect(dialog.querySelector('.copy-inspector-error')).toBeNull()
    expect(dialog.querySelector('.copy-inspector-counter')?.textContent).toBe(
      'Page 2 of 5',
    )
    expect(
      need<HTMLImageElement>(dialog, 'img.copy-inspector-image').getAttribute(
        'src',
      ),
    ).toBe(`/api/library/copies/${SHA_A}/pages/1?width=1200`)

    // Returning to page 1 clears prior error and tries loading cleanly; Retry recovers and keeps focus in dialog.
    await flush(() =>
      need<HTMLButtonElement>(
        dialog,
        '.copy-inspector-thumb[aria-label="Page 1"]',
      ).click(),
    )
    const retriedImg1 = need<HTMLImageElement>(
      dialog,
      'img.copy-inspector-image',
    )
    await flush(() => retriedImg1.dispatchEvent(new Event('error')))
    const retryBtn = need<HTMLButtonElement>(
      dialog,
      '.copy-inspector-error button',
    )
    act(() => retryBtn.focus())
    await flush(() => retryBtn.click())
    expect(dialog.querySelector('.copy-inspector-error')).toBeNull()
    expect(
      need<HTMLImageElement>(dialog, 'img.copy-inspector-image').getAttribute(
        'src',
      ),
    ).toBe(`/api/library/copies/${SHA_A}/pages/0?width=1200`)
    expect(dialog.contains(document.activeElement)).toBe(true)
  })

  it('appends ?v= asset versions with render_tags on CopyThumb and CopyPageInspector when Gate provides asset_versions', async () => {
    const adminAccount: Me = {
      user_id: 1,
      admin: true,
      can_download: true,
      can_stream: true,
      can_stamp: false,
      asset_versions: {
        page: '4-j1',
        tile: '3-j1',
        jxl: '1',
        render_tags: { '.pdf': 'xdeadbeef', '.epub': 'xcafebabe' },
      },
    }
    const data = baseCuration({
      editions: [
        {
          key: 'en',
          label: 'English',
          is_chapter_edition: false,
          matched: null,
          set: {
            key: 'en',
            sha256: SHA_D,
            picked: false,
            chapter: false,
            path: '/srv/sets/set.PDF',
            pages: 3,
            height: 1500,
            how: 'name',
            pair: null,
          },
          automatic: SHA_A,
          copies: [
            makeCopy({
              sha256: SHA_A,
              path: '/srv/vol/shown.cbz',
              pages: 6,
              shown: true,
            }),
          ],
        },
        {
          key: 'en (2)',
          label: 'English (2)',
          is_chapter_edition: false,
          matched: null,
          set: {
            key: 'en',
            sha256: SHA_E,
            picked: false,
            chapter: false,
            path: '/srv/sets/alt.cbz',
            pages: 3,
            height: 1500,
            how: 'name',
            pair: null,
          },
          automatic: null,
        },
        {
          key: 'raw',
          label: 'Raw',
          is_chapter_edition: true,
          matched: null,
          set: null,
          automatic: null,
          chapters: [
            makeChapter({
              sha256: SHA_C,
              path: '/srv/raw/ch001.epub',
              chapter_label: 'Chapter 1',
              pages: 4,
              start_page: 0,
            }),
          ],
        },
      ],
    })
    const host = mountWork(
      '/works/frieren-v01',
      seedFor(data),
      undefined,
      adminAccount,
    )

    const thumbSrc = (path: string) =>
      need<HTMLImageElement>(
        host,
        `button[aria-label="Inspect pages of ${path}"] img.copy-thumb`,
      ).getAttribute('src')

    expect(thumbSrc('/srv/vol/shown.cbz')).toBe(
      `/api/library/copies/${SHA_A}/thumb?v=${SHA_A}-0-3-j1`,
    )
    expect(thumbSrc('/srv/sets/set.PDF')).toBe(
      `/api/library/copies/${SHA_D}/thumb?v=${SHA_D}-0-3-j1-xdeadbeef`,
    )
    expect(thumbSrc('/srv/raw/ch001.epub')).toBe(
      `/api/library/copies/${SHA_C}/thumb?v=${SHA_C}-0-3-j1-xcafebabe`,
    )

    await flush(() =>
      need<HTMLButtonElement>(
        host,
        'button[aria-label="Inspect pages of /srv/sets/set.PDF"]',
      ).click(),
    )
    const dialog = need<HTMLElement>(host, '[role="dialog"][aria-modal="true"]')
    expect(
      need<HTMLImageElement>(dialog, 'img.copy-inspector-image').getAttribute(
        'src',
      ),
    ).toBe(
      `/api/library/copies/${SHA_D}/pages/0?width=1200&v=${SHA_D}-0-4-j1-xdeadbeef`,
    )
    const stripImgs = [
      ...dialog.querySelectorAll<HTMLImageElement>('.copy-inspector-thumb img'),
    ]
    expect(stripImgs.map((img) => img.getAttribute('src'))).toEqual([
      `/api/library/copies/${SHA_D}/pages/0?width=200&v=${SHA_D}-0-4-j1-xdeadbeef`,
      `/api/library/copies/${SHA_D}/pages/1?width=200&v=${SHA_D}-1-4-j1-xdeadbeef`,
      `/api/library/copies/${SHA_D}/pages/2?width=200&v=${SHA_D}-2-4-j1-xdeadbeef`,
    ])
  })

  it('loads volume copies/sets and first 12 chapter rows eagerly without decoding=async, keeping later chapter rows lazy', () => {
    const chapters: ChapterLine[] = Array.from({ length: 15 }, (_, idx) => {
      const hex = idx.toString(16).padStart(2, '0')
      const sha = `${hex}${'0'.repeat(62)}`
      return makeChapter({
        sha256: sha,
        path: `/srv/raw/ch${String(idx + 1).padStart(3, '0')}.cbz`,
        chapter_label: `Chapter ${idx + 1}`,
        pages: 20,
        start_page: idx * 20,
        spares:
          idx === 0 || idx === 13
            ? [
                {
                  sha256: `f${hex}${'0'.repeat(61)}`,
                  path: `/srv/raw/ch${String(idx + 1).padStart(3, '0')}-alt.cbz`,
                  pages: 20,
                  height: 1400,
                  how: 'name',
                  pair: null,
                  placed: null,
                  picked: false,
                  can_pick: false,
                },
              ]
            : [],
      })
    })
    const data = baseCuration({
      editions: [
        {
          key: 'en',
          label: 'English',
          is_chapter_edition: false,
          matched: null,
          set: {
            key: 'en',
            sha256: SHA_D,
            picked: false,
            chapter: false,
            path: '/srv/sets/v01.cbz',
            pages: 100,
            height: 1500,
            how: 'name',
            pair: null,
          },
          automatic: SHA_A,
          copies: [
            makeCopy({
              sha256: SHA_A,
              path: '/srv/vol/shown.cbz',
              shown: true,
            }),
            makeCopy({
              sha256: SHA_B,
              path: '/srv/vol/spare.cbz',
              shown: false,
            }),
          ],
        },
        {
          key: 'en (2)',
          label: 'English (2)',
          is_chapter_edition: false,
          matched: null,
          set: {
            key: 'en',
            sha256: SHA_E,
            picked: false,
            chapter: false,
            path: '/srv/sets/v01-alt.cbz',
            pages: 100,
            height: 1500,
            how: 'name',
            pair: null,
          },
          automatic: null,
        },
        {
          key: 'raw',
          label: 'Raw',
          is_chapter_edition: true,
          matched: null,
          set: null,
          automatic: null,
          chapters,
        },
      ],
    })
    const host = mountWork('/works/frieren-v01', seedFor(data))

    const volumeAndSetImgs = [
      ...host.querySelectorAll<HTMLImageElement>(
        '.work-curation-section[aria-label="Volume editions"] img.copy-thumb',
      ),
    ]
    expect(volumeAndSetImgs.length).toBe(4)
    for (const img of volumeAndSetImgs) {
      expect(img.getAttribute('loading')).toBe('eager')
      expect(img.getAttribute('decoding')).toBeNull()
    }

    const chapterRows = [
      ...host.querySelectorAll<HTMLElement>('li.chapter-row'),
    ]
    expect(chapterRows).toHaveLength(15)
    chapterRows.forEach((row, idx) => {
      const imgs = [...row.querySelectorAll<HTMLImageElement>('img.copy-thumb')]
      expect(imgs.length).toBeGreaterThan(0)
      for (const img of imgs) {
        expect(img.getAttribute('loading')).toBe(idx < 12 ? 'eager' : 'lazy')
        expect(img.getAttribute('decoding')).toBeNull()
      }
    })
  })

  it('defers held styling and waiting labels until WAIT_DRAWN_AFTER_MS while enforcing busyRef at 0ms for placement and radio picks', async () => {
    const putDeferred = deferred<Response>()
    const pickDeferred = deferred<Response>()
    const refreshDeferred = deferred<Response>()
    const requests: { url: string; method: string | undefined }[] = []

    const data = baseCuration({
      chapter_entry: true,
      volume: null,
      target_volumes: [
        {
          series: 'Frieren',
          series_label: 'Frieren',
          volume: 1,
          title: 'Frieren v01',
          slug: 'frieren-v01',
          same_series: true,
        },
      ],
      editions: [
        {
          key: 'en',
          label: 'English',
          is_chapter_edition: false,
          matched: null,
          set: null,
          automatic: SHA_A,
          copies: [
            makeCopy({ sha256: SHA_A, path: '/srv/en/a.cbz', shown: true }),
            makeCopy({ sha256: SHA_B, path: '/srv/en/b.cbz', shown: false }),
          ],
        },
        {
          key: 'raw',
          label: 'Raw',
          is_chapter_edition: true,
          matched: null,
          set: null,
          automatic: null,
          chapters: [
            makeChapter({
              sha256: SHA_C,
              path: '/srv/raw/ch001.cbz',
              chapter_label: 'Chapter 1',
              pages: 20,
              start_page: 0,
              can_split: true,
              split_pair_id: 77,
            }),
          ],
        },
      ],
    })

    vi.stubGlobal(
      'fetch',
      vi.fn((input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input)
        requests.push({ url, method: init?.method })
        if (
          url === `/api/library/chapters/${SHA_C}/placement` &&
          init?.method === 'PUT'
        ) {
          return putDeferred.promise
        }
        if (
          url === `/api/library/copies/${SHA_B}/pick` &&
          init?.method === 'POST'
        ) {
          return pickDeferred.promise
        }
        if (url === '/api/library/works/frieren-v01/curation') {
          return refreshDeferred.promise
        }
        return Promise.resolve(new Response(null, { status: 404 }))
      }),
    )

    const host = mountWork('/works/frieren-v01', seedFor(data))
    holdTheClock()

    // 1. Open placement picker and submit Put in volume.
    await flush(() =>
      need<HTMLButtonElement>(host, 'button[name="put-in-volume"]').click(),
    )
    const combobox = need<HTMLInputElement>(
      host,
      '.placement-picker input[role="combobox"]',
    )
    await flush(() => chooseTargetOption(host, 'v01 — Frieren v01'))
    const confirmBtn = need<HTMLButtonElement>(
      host,
      'button[name="confirm-placement"]',
    )
    const cancelBtn = need<HTMLButtonElement>(
      host,
      'button[name="cancel-placement"]',
    )
    const splitBtn = need<HTMLButtonElement>(
      host,
      'button[name="chapter-split"]',
    )

    await flush(() => confirmBtn.click())

    // At 0ms and WAIT_DRAWN_AFTER_MS - 1: no visual dim/label flash yet!
    for (const ms of [0, WAIT_DRAWN_AFTER_MS - 1]) {
      if (ms > 0) pass(ms)
      expect(confirmBtn.textContent).toBe('Put in volume')
      expect(confirmBtn.getAttribute('aria-disabled')).toBe('false')
      expect(cancelBtn.getAttribute('aria-disabled')).toBe('false')
      expect(splitBtn.getAttribute('aria-disabled')).toBe('false')
      expect(combobox.disabled).toBe(false)
    }

    // Immediate 0ms guard rejects double-submit, Cancel, Put-in-volume reopen, combobox edits, and Split… while in flight.
    await flush(() => confirmBtn.click())
    await flush(() => cancelBtn.click())
    await flush(() =>
      need<HTMLButtonElement>(host, 'button[name="put-in-volume"]').click(),
    )
    await act(async () => {
      setInputValue(combobox, '')
    })
    await flush(() => splitBtn.click())
    expect(combobox.value).toBe('v01 — Frieren v01')
    expect(requests.filter((r) => r.url.endsWith('/placement'))).toHaveLength(1)
    expect(host.querySelector('.placement-picker')).not.toBeNull()
    expect(host.querySelector('.split-confirm')).toBeNull()

    // Once WAIT_DRAWN_AFTER_MS elapses while still pending, held + "Placing…" appear.
    pass(1)
    expect(confirmBtn.textContent).toBe('Placing…')
    expect(confirmBtn.getAttribute('aria-disabled')).toBe('true')
    expect(cancelBtn.getAttribute('aria-disabled')).toBe('true')
    expect(splitBtn.getAttribute('aria-disabled')).toBe('true')
    expect(combobox.disabled).toBe(true)

    // Complete placement and verify fast radio pick does NOT dim buttons before WAIT_DRAWN_AFTER_MS.
    await flush(() => putDeferred.resolve(jsonResponse({ derive: {} })))
    await flush(() => refreshDeferred.resolve(jsonResponse(data)))
    expect(splitBtn.getAttribute('aria-disabled')).toBe('false')

    const radioB = need<HTMLInputElement>(
      host,
      `input[data-choice="copies:en:${SHA_B}"]`,
    )
    await flush(() => radioB.click())
    pass(WAIT_DRAWN_AFTER_MS - 1)
    expect(radioB.disabled).toBe(false)
    expect(splitBtn.getAttribute('aria-disabled')).toBe('false')
    expect(
      need<HTMLButtonElement>(
        host,
        'button[name="put-in-volume"]',
      ).getAttribute('aria-disabled'),
    ).toBe('false')

    pass(1)
    expect(splitBtn.getAttribute('aria-disabled')).toBe('true')
    expect(radioB.disabled).toBe(false)

    await flush(() => pickDeferred.resolve(jsonResponse({ derive: {} })))
  })
})

describe('WorkCuration navigation, route guards, and empty states', () => {
  it('returns to /series/:id or / via .page-back, and falls back to / on direct URL open', async () => {
    const workData = baseCuration()
    const seed = seedFor(workData)
    function TrackedRoutes() {
      useBackTracker()
      const loc = useLocation()
      return (
        <>
          <div data-testid="loc">{`${loc.pathname}${loc.search}`}</div>
          <Routes>
            <Route
              path="/"
              element={<Link to="/works/frieren-v01">Open</Link>}
            />
            <Route
              path="/series/:id"
              element={
                <Link to="/works/frieren-v01">Chapters &amp; copies</Link>
              }
            />
            <Route path="/works/:slug" element={<WorkCuration />} />
          </Routes>
        </>
      )
    }

    // From /series/3 -> /works/frieren-v01 -> Back steps back to /series/3.
    seedReads(seed.reads, seed.list)
    window.history.replaceState({ idx: 0 }, '')
    const fromSeries = mount(
      <MemoryRouter initialEntries={['/series/3']}>
        <DocumentReads value={seed.reads}>
          <TrackedRoutes />
        </DocumentReads>
      </MemoryRouter>,
    )
    window.history.replaceState({ idx: 1 }, '')
    await flush(() => need<HTMLAnchorElement>(fromSeries, 'a').click())
    const backToSeries = need<HTMLButtonElement>(fromSeries, 'button.page-back')
    expect(backToSeries.textContent).toBe('Series')
    await flush(() => backToSeries.click())
    expect(need(fromSeries, '[data-testid="loc"]').textContent).toBe(
      '/series/3',
    )

    // From / -> /works/frieren-v01 -> Back steps back to /.
    forgetBack()
    window.history.replaceState({ idx: 0 }, '')
    const fromLibrary = mount(
      <MemoryRouter initialEntries={['/']}>
        <DocumentReads value={seed.reads}>
          <TrackedRoutes />
        </DocumentReads>
      </MemoryRouter>,
    )
    window.history.replaceState({ idx: 1 }, '')
    await flush(() => need<HTMLAnchorElement>(fromLibrary, 'a').click())
    const backToLibrary = need<HTMLButtonElement>(
      fromLibrary,
      'button.page-back',
    )
    expect(backToLibrary.textContent).toBe('Library')
    await flush(() => backToLibrary.click())
    expect(need(fromLibrary, '[data-testid="loc"]').textContent).toBe('/')

    // Direct URL open (idx 0) -> falls back to /.
    forgetBack()
    window.history.replaceState({ idx: 0 }, '')
    const direct = mount(
      <MemoryRouter initialEntries={['/works/frieren-v01']}>
        <DocumentReads value={seed.reads}>
          <TrackedRoutes />
        </DocumentReads>
      </MemoryRouter>,
    )
    const directBack = need<HTMLButtonElement>(direct, 'button.page-back')
    expect(directBack.textContent).toBe('Library')
    await flush(() => directBack.click())
    expect(need(direct, '[data-testid="loc"]').textContent).toBe('/')
  })

  it('shows an explicit error with no Retry button when slug is missing, and renders empty-curation message and standalone book title', () => {
    const noSlug = mount(
      <MemoryRouter initialEntries={['/works']}>
        <Routes>
          <Route path="/works" element={<WorkCuration />} />
        </Routes>
      </MemoryRouter>,
    )
    expect(noSlug.querySelector('[role="alert"]')?.textContent).toBe(
      'No work specified.',
    )
    expect(noSlug.querySelector('.work-curation-error button')).toBeNull()

    const book = baseCuration({
      slug: 'autumn-lamp',
      title: 'Autumn Lamp',
      volume: null,
      series: null,
    })
    const host = mountWork('/works/autumn-lamp', seedFor(book))
    expect(document.title).toBe('Autumn Lamp — taiyaku')
    expect(host.querySelector('.work-curation-series')).toBeNull()
    expect(host.querySelector('h1')?.textContent).toBe('Autumn Lamp')
    expect(host.querySelector('.work-curation-empty')?.textContent).toBe(
      'This work has no multiple copies, placed chapters, or split matches.',
    )
  })

  it('resets open confirms, pickers, and stale mutation answers when switching between /works/:slug routes mid-flight', async () => {
    const workA = baseCuration({
      slug: 'work-a',
      title: 'Work A',
      volume: 1,
      editions: [
        {
          key: 'en',
          label: 'English',
          is_chapter_edition: false,
          matched: { id: 41, score: 0.95, accepted: false },
          set: null,
          automatic: SHA_A,
          copies: [
            makeCopy({ sha256: SHA_A, path: '/srv/a.cbz', shown: true }),
          ],
        },
      ],
    })
    const workB = baseCuration({
      slug: 'work-b',
      title: 'Work B',
      volume: 2,
      editions: [
        {
          key: 'raw',
          label: 'Raw',
          is_chapter_edition: false,
          matched: null,
          set: null,
          automatic: SHA_B,
          copies: [
            makeCopy({ sha256: SHA_B, path: '/srv/b.cbz', shown: true }),
          ],
        },
      ],
    })
    const splitOut = deferred<Response>()
    const refreshOut = deferred<Response>()
    let moveFn!: (to: string) => void

    vi.stubGlobal(
      'fetch',
      vi.fn((input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input)
        if (url === '/api/library/works/work-a/curation') {
          return Promise.resolve(jsonResponse(workA))
        }
        if (url === '/api/library/works/work-b/curation') {
          return Promise.resolve(jsonResponse(workB))
        }
        if (
          url === '/api/library/matches/41/split' &&
          init?.method === 'POST'
        ) {
          return splitOut.promise
        }
        return refreshOut.promise
      }),
    )

    function NavHarness() {
      const navigate = useNavigate()
      moveFn = (to) => {
        void navigate(to)
      }
      return (
        <Routes>
          <Route path="/works/:slug" element={<WorkCuration />} />
        </Routes>
      )
    }

    const host = mount(
      <MemoryRouter initialEntries={['/works/work-a']}>
        <NavHarness />
      </MemoryRouter>,
    )
    await land()

    await flush(() =>
      need<HTMLButtonElement>(host, 'button[name="split"]').click(),
    )
    expect(host.querySelector('.split-confirm')).not.toBeNull()
    await flush(() =>
      need<HTMLButtonElement>(host, 'button[name="confirm-split"]').click(),
    )

    // Switch route while work-a's POST split is still in flight.
    await flush(() => moveFn('/works/work-b'))
    await land()
    expect(host.querySelector('h1')?.textContent).toBe('Volume 2')
    expect(host.querySelector('.split-confirm')).toBeNull()

    // Late rejection from work-a must not show an alert on work-b.
    await flush(() =>
      splitOut.reject(new Error('/api/library/matches/41/split: 409 busy')),
    )
    await land()
    expect(host.querySelector('[role="alert"]')).toBeNull()
    expect(host.querySelector('h1')?.textContent).toBe('Volume 2')
  })

  it('invalidates in-flight mutations synchronously at commit under StrictMode when navigating between slugs', async () => {
    const workA = baseCuration({
      slug: 'work-a',
      title: 'Work A',
      volume: 1,
      editions: [
        {
          key: 'en',
          label: 'English',
          is_chapter_edition: false,
          matched: { id: 41, score: 0.95, accepted: false },
          set: null,
          automatic: SHA_A,
          copies: [
            makeCopy({ sha256: SHA_A, path: '/srv/a.cbz', shown: true }),
            makeCopy({ sha256: SHA_B, path: '/srv/b.cbz', shown: false }),
            makeCopy({ sha256: SHA_C, path: '/srv/c.cbz', shown: false }),
          ],
        },
      ],
    })
    const workB = baseCuration({
      slug: 'work-b',
      title: 'Work B',
      volume: 2,
      editions: [
        {
          key: 'raw',
          label: 'Raw',
          is_chapter_edition: false,
          matched: null,
          set: null,
          automatic: SHA_D,
          copies: [
            makeCopy({ sha256: SHA_D, path: '/srv/d.cbz', shown: true }),
          ],
        },
      ],
    })

    const splitOut = deferred<Response>()
    const pickBOut = deferred<Response>()
    let pickCCalls = 0
    let onCommitWorkB: (() => void) | undefined
    let moveFn!: (to: string) => void

    const microtaskJson = (body: unknown) =>
      ({
        ok: true,
        status: 200,
        json: () => Promise.resolve(body),
        text: () => Promise.resolve(JSON.stringify(body)),
      }) as Response

    vi.stubGlobal(
      'fetch',
      vi.fn((input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input)
        if (url === '/api/library/works/work-a/curation') {
          return Promise.resolve(microtaskJson(workA))
        }
        if (url === '/api/library/works/work-b/curation') {
          return Promise.resolve(microtaskJson(workB))
        }
        if (
          url === '/api/library/matches/41/split' &&
          init?.method === 'POST'
        ) {
          return splitOut.promise
        }
        if (
          url === `/api/library/copies/${SHA_B}/pick` &&
          init?.method === 'POST'
        ) {
          return pickBOut.promise
        }
        if (
          url === `/api/library/copies/${SHA_C}/pick` &&
          init?.method === 'POST'
        ) {
          pickCCalls += 1
          return Promise.resolve(microtaskJson({ derive: {} }))
        }
        return Promise.resolve(new Response(null, { status: 404 }))
      }),
    )

    function NavHarness() {
      const [pathname, setPathname] = useState('/works/work-a')
      moveFn = (to) => {
        setPathname(to)
      }
      // Settles the in-flight mutation at commit time (before passive effects run),
      // exercising the real-browser window between layout commit and passive cleanup.
      useLayoutEffect(() => {
        if (pathname === '/works/work-b') {
          const cb = onCommitWorkB
          onCommitWorkB = undefined
          cb?.()
        }
      }, [pathname])
      return (
        <Router
          location={{
            pathname,
            search: '',
            hash: '',
            state: null,
            key: pathname,
          }}
          navigator={{
            createHref: (to) =>
              typeof to === 'string' ? to : (to.pathname ?? ''),
            go: () => {},
            push: () => {},
            replace: () => {},
          }}
        >
          <Routes>
            <Route path="/works/:slug" element={<WorkCuration />} />
          </Routes>
        </Router>
      )
    }

    // 1. Late rejection settling right after commit (before passive effects run)
    // must not write a refusal banner onto work-b.
    const host = mount(
      <StrictMode>
        <NavHarness />
      </StrictMode>,
    )
    await land()

    await flush(() =>
      need<HTMLButtonElement>(host, 'button[name="split"]').click(),
    )
    await flush(() =>
      need<HTMLButtonElement>(host, 'button[name="confirm-split"]').click(),
    )

    const committed1 = deferred<void>()
    onCommitWorkB = () => {
      splitOut.reject(new Error('/api/library/matches/41/split: 409 busy'))
      committed1.resolve()
    }
    await withoutAct(async () => {
      moveFn('/works/work-b')
      await committed1.promise
      for (let i = 0; i < 10; i++) await Promise.resolve()
      await new Promise((r) => setTimeout(r, 20))
    })
    await land()
    expect(host.querySelector('[role="alert"]')).toBeNull()
    expect(host.querySelector('h1')?.textContent).toBe('Volume 2')

    // 2. Late resolution settling right after commit (before passive effects run)
    // must not drain a queued follow-up pick for the departed slug.
    unmount(host)

    const host2 = mount(
      <StrictMode>
        <NavHarness />
      </StrictMode>,
    )
    await land()

    await flush(() =>
      need<HTMLInputElement>(
        host2,
        `input[data-choice="copies:en:${SHA_B}"]`,
      ).click(),
    )
    await flush(() =>
      need<HTMLInputElement>(
        host2,
        `input[data-choice="copies:en:${SHA_C}"]`,
      ).click(),
    )

    const committed2 = deferred<void>()
    onCommitWorkB = () => {
      pickBOut.resolve(microtaskJson({ derive: {} }))
      committed2.resolve()
    }
    await withoutAct(async () => {
      moveFn('/works/work-b')
      await committed2.promise
      for (let i = 0; i < 10; i++) await Promise.resolve()
      await new Promise((r) => setTimeout(r, 20))
    })
    await land()
    expect(pickCCalls).toBe(0)
    expect(host2.querySelector('[role="alert"]')).toBeNull()
    expect(host2.querySelector('h1')?.textContent).toBe('Volume 2')
  })
})

describe('WorkCuration volume matches, Split…, and Kept apart', () => {
  it('marks an edition an admin accepted, by its own pair or a copy pair, and no automatic one', () => {
    const data = baseCuration({
      editions: [
        {
          key: 'en',
          label: 'English',
          is_chapter_edition: false,
          matched: { id: 5, score: 0.738, accepted: true },
          set: null,
          automatic: null,
        },
        {
          key: 'fr',
          label: 'French',
          is_chapter_edition: false,
          matched: { id: 8, score: 0.934, accepted: false },
          set: null,
          automatic: null,
        },
        {
          key: 'raw',
          label: 'Raw',
          is_chapter_edition: false,
          matched: null,
          set: null,
          automatic: SHA_C,
          copies: [
            makeCopy({
              sha256: SHA_C,
              path: '/srv/raw.cbz',
              shown: true,
              how: 'content',
              pair: { id: 9, score: 0.716, accepted: true },
            }),
          ],
        },
      ],
    })
    const host = mountWork('/works/frieren-v01', seedFor(data))
    const marks = [...host.querySelectorAll('.mark-list li > .mark > p')].map(
      (p) => p.textContent,
    )
    expect(marks).toEqual([
      'en matched by content · 0.74 · accepted',
      'fr matched by content · 0.93',
      'raw matched by content · 0.72 · accepted',
    ])
  })

  it('shows one mark per content-matched edition (direct or spare-derived) above Kept apart', () => {
    const data = baseCuration({
      editions: [
        {
          key: 'raw',
          label: 'Raw',
          is_chapter_edition: false,
          matched: null,
          set: null,
          automatic: SHA_A,
          copies: [
            makeCopy({ sha256: SHA_A, path: '/srv/raw.cbz', shown: true }),
          ],
        },
        {
          key: 'en',
          label: 'English',
          is_chapter_edition: false,
          matched: { id: 5, score: 0.934, accepted: false },
          set: null,
          automatic: SHA_B,
          copies: [
            makeCopy({
              sha256: SHA_B,
              path: '/srv/en.cbz',
              shown: true,
              how: 'content',
              pair: { id: 5, score: 0.934, accepted: false },
            }),
          ],
        },
        {
          key: 'fr',
          label: 'French',
          is_chapter_edition: false,
          matched: null,
          set: null,
          automatic: SHA_C,
          copies: [
            makeCopy({
              sha256: SHA_C,
              path: '/srv/fr.cbz',
              shown: true,
              how: 'content',
              pair: { id: 8, score: 0.916, accepted: false },
            }),
          ],
        },
      ],
      kept_apart: [
        {
          kind: 'volume',
          id: 9,
          split: 9,
          series: 'Frieren',
          volume: 5,
          volume_end: null,
          slug: 'frieren-v05',
        },
      ],
    })
    const host = mountWork('/works/frieren-v01', seedFor(data))
    const marks = [...host.querySelectorAll('.mark-list li > .mark > p')].map(
      (p) => p.textContent,
    )
    expect(marks).toEqual([
      'en matched by content · 0.93',
      'fr matched by content · 0.92',
    ])
    const sections = [...host.querySelectorAll('.work-curation-section')].map(
      (s) => s.getAttribute('aria-label'),
    )
    expect(sections).toEqual(['Volume editions', 'Kept apart'])
    expect(
      need<HTMLButtonElement>(
        host,
        'button[name="split"][data-key="fr"]',
      ).getAttribute('data-pair'),
    ).toBe('8')
  })

  it('uses "book" wording for single-file, multi-file, and copy-set Split confirms when series is null, and "volume" wording for copy sets', async () => {
    const bookSingle = baseCuration({
      slug: 'book-1',
      title: 'Standalone Book',
      volume: null,
      series: null,
      editions: [
        {
          key: 'en',
          label: 'en',
          is_chapter_edition: false,
          matched: { id: 1, score: 0.95, accepted: false },
          set: null,
          automatic: SHA_A,
          copies: [
            makeCopy({ sha256: SHA_A, path: '/srv/book-en.cbz', shown: true }),
          ],
        },
      ],
    })
    const hostSingle = mountWork('/works/book-1', seedFor(bookSingle))
    await flush(() =>
      need<HTMLButtonElement>(hostSingle, 'button[name="split"]').click(),
    )
    const confirmSingle = need(hostSingle, '.split-confirm')
    expect(confirmSingle.getAttribute('aria-label')).toBe(
      'Split en off this book',
    )
    expect(confirmSingle.querySelector('p')?.textContent).toBe(
      'Split en off this book? Its file goes back to where its own name puts it, unless it matches another book or volume.',
    )

    const bookMulti = baseCuration({
      slug: 'book-2',
      title: 'Standalone Book 2',
      volume: null,
      series: null,
      editions: [
        {
          key: 'en',
          label: 'en',
          is_chapter_edition: false,
          matched: { id: 2, score: 0.95, accepted: false },
          set: null,
          automatic: SHA_A,
          copies: [
            makeCopy({ sha256: SHA_A, path: '/srv/book-1.cbz', shown: true }),
            makeCopy({ sha256: SHA_B, path: '/srv/book-2.cbz', shown: false }),
          ],
        },
      ],
    })
    const hostMulti = mountWork('/works/book-2', seedFor(bookMulti))
    await flush(() =>
      need<HTMLButtonElement>(hostMulti, 'button[name="split"]').click(),
    )
    expect(hostMulti.querySelector('.split-confirm p')?.textContent).toBe(
      'Split en off this book? Its 2 files go back to where their names put them, unless they match another book or volume.',
    )

    const bookSet = baseCuration({
      slug: 'book-3',
      title: 'Standalone Book 3',
      volume: null,
      series: null,
      editions: [
        {
          key: 'ja',
          label: 'ja',
          is_chapter_edition: false,
          matched: null,
          set: {
            key: 'ja',
            sha256: SHA_A,
            picked: false,
            chapter: false,
            path: '/srv/ja1.cbz',
            pages: 100,
            height: 1500,
            how: 'name',
            pair: null,
          },
          automatic: SHA_A,
        },
        {
          key: 'ja-2',
          label: 'ja-2',
          is_chapter_edition: false,
          matched: { id: 3, score: 0.94, accepted: false },
          set: {
            key: 'ja',
            sha256: SHA_B,
            picked: false,
            chapter: false,
            path: '/srv/ja2.cbz',
            pages: 100,
            height: 1500,
            how: 'content',
            pair: { id: 3, score: 0.94, accepted: false },
          },
          automatic: null,
        },
      ],
    })
    const hostSet = mountWork('/works/book-3', seedFor(bookSet))
    await flush(() =>
      need<HTMLButtonElement>(hostSet, 'button[name="split"]').click(),
    )
    const confirmSet = need(hostSet, '.split-confirm')
    expect(confirmSet.getAttribute('aria-label')).toBe(
      'Split ja-2 and ja off this book',
    )
    expect(confirmSet.querySelector('p')?.textContent).toBe(
      'Split ja-2 off this book? ja goes with it, as a copy of the same book: their files go back to where their names put them, unless they match another book or volume.',
    )

    // Volume copy-set wording with 3 siblings ("ja-2 and ja-3 go with it").
    const volumeSet3 = baseCuration({
      editions: [
        ...bookSet.editions,
        {
          key: 'ja-3',
          label: 'ja-3',
          is_chapter_edition: false,
          matched: null,
          set: {
            key: 'ja',
            sha256: SHA_C,
            picked: false,
            chapter: false,
            path: '/srv/ja3.cbz',
            pages: 100,
            height: 1500,
            how: 'content',
            pair: null,
          },
          automatic: null,
        },
      ],
    })
    const hostVolSet = mountWork('/works/frieren-v01', seedFor(volumeSet3))
    await flush(() =>
      need<HTMLButtonElement>(hostVolSet, 'button[name="split"]').click(),
    )
    expect(hostVolSet.querySelector('.split-confirm p')?.textContent).toBe(
      'Split ja-2 off this volume? ja and ja-3 go with it, as copies of the same volume: their files go back to where their names put them, unless they match another book or volume.',
    )
  })

  it('cancels Split… without sending, holds Splitting… while out, invalidates library views, and lands focus cleanly or leaves focus where user moved it', async () => {
    const edKey = 'en "alt"\\1'
    const initial = baseCuration({
      editions: [
        {
          key: edKey,
          label: edKey,
          is_chapter_edition: false,
          matched: { id: 12, score: 0.94, accepted: false },
          set: null,
          automatic: SHA_A,
          copies: [
            makeCopy({ sha256: SHA_A, path: '/srv/en-1.cbz', shown: true }),
            makeCopy({ sha256: SHA_B, path: '/srv/en-2.cbz', shown: false }),
          ],
        },
      ],
    })
    const afterSplit = baseCuration({
      editions: [],
      kept_apart: [
        {
          kind: 'volume',
          id: 12,
          split: 7,
          series: 'Frieren',
          volume: 5.5,
          volume_end: null,
          slug: 'frieren-v05.5',
        },
      ],
    })
    const afterUndo = baseCuration({
      editions: initial.editions,
      kept_apart: [],
    })

    const splitDeferred = deferred<Response>()
    const undoDeferred = deferred<Response>()
    const refresh1 = deferred<Response>()
    const refresh2 = deferred<Response>()
    let curationGets = 0
    const requests: { url: string; method?: string; body?: unknown }[] = []

    vi.stubGlobal(
      'fetch',
      vi.fn((input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input)
        requests.push({
          url,
          method: init?.method,
          ...(init?.body ? { body: JSON.parse(String(init.body)) } : {}),
        })
        if (url === '/api/library/works/frieren-v01/curation') {
          curationGets += 1
          return curationGets === 1 ? refresh1.promise : refresh2.promise
        }
        if (
          url === '/api/library/matches/12/split' &&
          init?.method === 'POST'
        ) {
          return splitDeferred.promise
        }
        if (
          url === '/api/library/matches/12/split' &&
          init?.method === 'DELETE'
        ) {
          return undoDeferred.promise
        }
        return Promise.resolve(new Response(null, { status: 404 }))
      }),
    )

    // Pre-populate a library view read to confirm invalidateLibraryViews marks it stale.
    const serRead = seriesRead(3)
    writeRead(serRead, {
      series: {
        id: 3,
        title: 'Frieren',
        works: 1,
        editions: 1,
        aligned: 0,
        added: 1,
        unread: 0,
        cover: null,
        titles: [],
      },
      works: [],
    })
    expect(entryOf(serRead)?.stale).toBe(false)

    const initialSeed = seedFor(initial)
    seedReads(initialSeed.reads, initialSeed.list)
    const outer = mount(
      <div>
        <button type="button" data-testid="outside">
          Outside
        </button>
        <MemoryRouter initialEntries={['/works/frieren-v01']}>
          <DocumentReads value={initialSeed.reads}>
            <Routes>
              <Route path="/works/:slug" element={<WorkCuration />} />
            </Routes>
          </DocumentReads>
        </MemoryRouter>
      </div>,
    )
    holdTheClock()

    // Open Split… -> Split… itself becomes held, Cancel returns focus without fetching.
    const splitBtn = need<HTMLButtonElement>(outer, 'button[name="split"]')
    await flush(() => splitBtn.click())
    expect(holdOf(splitBtn)).toBe('held')
    expect(outer.querySelector('.split-confirm p')?.textContent).toContain(
      'Its 2 files go back',
    )
    await flush(() =>
      need<HTMLButtonElement>(outer, 'button[name="cancel-split"]').click(),
    )
    expect(outer.querySelector('.split-confirm')).toBeNull()
    expect(document.activeElement).toBe(splitBtn)
    expect(requests).toEqual([])

    // Confirm Split… -> delayed "Splitting…" and held buttons, invalidates library views.
    await flush(() => splitBtn.click())
    const confirmBtn = need<HTMLButtonElement>(
      outer,
      'button[name="confirm-split"]',
    )
    await flush(() => confirmBtn.click())
    expect(confirmBtn.textContent).toBe(`Split ${edKey}`)
    // Cancel while in flight is rejected by busyRef.
    await flush(() =>
      need<HTMLButtonElement>(outer, 'button[name="cancel-split"]').click(),
    )
    expect(outer.querySelector('.split-confirm')).not.toBeNull()
    pass(WAIT_DRAWN_AFTER_MS)
    expect(confirmBtn.textContent).toBe('Splitting…')
    expect(holdOf(confirmBtn)).toBe('held')
    expect(
      holdOf(need<HTMLButtonElement>(outer, 'button[name="cancel-split"]')),
    ).toBe('held')

    await flush(() => splitDeferred.resolve(jsonResponse({ split: [12] })))
    expect(entryOf(serRead)?.stale).toBe(true)
    expect(outer.querySelector('.split-confirm')).not.toBeNull()
    await flush(() => refresh1.resolve(jsonResponse(afterSplit)))

    const undoBtn = need<HTMLButtonElement>(
      outer,
      'button[name="undo-split"][data-pair="12"]',
    )
    expect(document.activeElement).toBe(undoBtn)
    expect(outer.textContent).toContain('kept apart from Frieren v05.5')

    // Press Undo -> delayed "Undoing…", user moves focus outside while refresh is out -> stays outside.
    await flush(() => undoBtn.click())
    pass(WAIT_DRAWN_AFTER_MS)
    expect(undoBtn.textContent).toBe('Undoing…')
    await flush(() => undoDeferred.resolve(jsonResponse({ derive: {} })))
    const outsideBtn = need<HTMLButtonElement>(outer, '[data-testid="outside"]')
    act(() => outsideBtn.focus())
    await flush(() => refresh2.resolve(jsonResponse(afterUndo)))
    expect(document.activeElement).toBe(outsideBtn)
  })

  it('shows refresh error alert when read after Split fails, and falls back focus to root when no Undo matches', async () => {
    const initial = baseCuration({
      editions: [
        {
          key: 'en',
          label: 'English',
          is_chapter_edition: false,
          matched: { id: 22, score: 0.94, accepted: false },
          set: null,
          automatic: SHA_A,
          copies: [
            makeCopy({ sha256: SHA_A, path: '/srv/en.cbz', shown: true }),
          ],
        },
      ],
    })
    let failRefresh = true
    vi.stubGlobal(
      'fetch',
      vi.fn((input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input)
        if (
          url === '/api/library/matches/22/split' &&
          init?.method === 'POST'
        ) {
          return Promise.resolve(jsonResponse({ split: [999] }))
        }
        if (url === '/api/library/works/frieren-v01/curation') {
          return failRefresh
            ? Promise.resolve(
                new Response('curation refresh failed', { status: 500 }),
              )
            : Promise.resolve(jsonResponse({ ...initial, editions: [] }))
        }
        return Promise.resolve(new Response(null, { status: 404 }))
      }),
    )

    const host = mountWork('/works/frieren-v01', seedFor(initial))
    await flush(() =>
      need<HTMLButtonElement>(host, 'button[name="split"]').click(),
    )
    await flush(() =>
      need<HTMLButtonElement>(host, 'button[name="confirm-split"]').click(),
    )
    await land()
    expect(host.querySelector('.split-confirm')).toBeNull()
    expect(host.querySelector('[role="alert"]')?.textContent).toBe(
      'curation refresh failed',
    )

    // Retry split where refresh succeeds with empty editions -> focus lands on .work-curation root.
    failRefresh = false
    await flush(() =>
      need<HTMLButtonElement>(host, 'button[name="split"]').click(),
    )
    await flush(() =>
      need<HTMLButtonElement>(host, 'button[name="confirm-split"]').click(),
    )
    await land()
    expect(document.activeElement).toBe(need(host, '.work-curation'))
  })

  it('formats volume, range, unnumbered, multi-pair, and chapter Kept apart lines and undoes volume split to rejoined Split…', async () => {
    const initial = baseCuration({
      editions: [],
      kept_apart: [
        {
          kind: 'volume',
          id: 10,
          split: 5,
          series: 'Frieren',
          volume: 1,
          volume_end: 3,
          slug: 'frieren-v01-03',
        },
        {
          kind: 'volume',
          id: 11,
          split: 5,
          series: 'Frieren',
          volume: 1,
          volume_end: 3,
          slug: 'frieren-v01-03',
        },
        {
          kind: 'volume',
          id: 12,
          split: 5,
          series: 'Frieren (fan)',
          volume: 10.5,
          volume_end: 12,
          slug: 'frieren-fan-v10-12',
        },
        {
          kind: 'volume',
          id: 13,
          split: 5,
          series: 'Bonus Book',
          volume: null,
          volume_end: null,
          slug: '',
        },
        {
          kind: 'chapter',
          id: 21,
          split: 5,
          chapter_sha256: SHA_A,
          chapter_path: '/srv/raw/ch001.cbz',
          series: 'Spin-off',
          volume: null,
          volume_end: null,
          slug: 'spinoff-chapters',
          is_volume_side: true,
        },
        {
          kind: 'chapter',
          id: 22,
          split: 6,
          chapter_sha256: SHA_B,
          chapter_path: null,
          series: 'Frieren',
          volume: 2,
          volume_end: null,
          slug: '',
          is_volume_side: false,
        },
      ],
    })
    const rejoined = baseCuration({
      editions: [
        {
          key: 'fr',
          label: 'French',
          is_chapter_edition: false,
          matched: { id: 11, score: 0.91, accepted: false },
          set: null,
          automatic: SHA_C,
          copies: [
            makeCopy({ sha256: SHA_C, path: '/srv/fr.cbz', shown: true }),
          ],
        },
      ],
      kept_apart: [],
    })
    const deleted: string[] = []
    vi.stubGlobal(
      'fetch',
      vi.fn((input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input)
        if (init?.method === 'DELETE') {
          deleted.push(url)
          return Promise.resolve(jsonResponse({ derive: {} }))
        }
        if (url === '/api/library/works/frieren-v01/curation') {
          return Promise.resolve(jsonResponse(rejoined))
        }
        return Promise.resolve(new Response(null, { status: 404 }))
      }),
    )

    const host = mountWork('/works/frieren-v01', seedFor(initial))
    const items = [...host.querySelectorAll('.kept-apart-list li p')].map(
      (p) => p.textContent,
    )
    expect(items).toEqual([
      'kept apart from Frieren v01–03, Frieren (fan) v10.5–12 and Bonus Book',
      'kept apart from ch001 (Spin-off)',
      `kept apart from Frieren v02 (${SHA_B.slice(0, 8)})`,
    ])
    // Unlinked volume slug renders plain text rather than a broken link.
    expect(
      host.querySelectorAll('.kept-apart-list li')[0].querySelectorAll('a'),
    ).toHaveLength(2)

    const undoVol = need<HTMLButtonElement>(
      host,
      'button[name="undo-split"][data-pair="10"]',
    )
    await flush(() => undoVol.click())
    await land()
    expect(deleted).toEqual(['/api/library/matches/10/split'])
    expect(document.activeElement).toBe(
      need(host, 'button[name="split"][data-pair="11"]'),
    )
  })
})

describe('WorkCuration volume copies, copy sets, and pick queue', () => {
  it.each(['pick', 'height', 'pages', 'name', null] as const)(
    'describes how the shown copy was chosen when shown_by is %s',
    (shownBy) => {
      const expected = {
        pick: 'Shown: picked by hand',
        height: 'Shown: tallest pages',
        pages: 'Shown: most pages',
        name: 'Shown: first by name',
        null: 'Shown',
      }[String(shownBy)]
      const data = baseCuration({
        editions: [
          {
            key: 'en',
            label: 'English',
            is_chapter_edition: false,
            matched: null,
            set: null,
            automatic: SHA_A,
            copies: [
              makeCopy({
                sha256: SHA_A,
                path: '/srv/a.cbz',
                height: null,
                shown: true,
                shown_by: shownBy,
              }),
              makeCopy({
                sha256: SHA_B,
                path: '/srv/b.cbz',
                shown: false,
                how: 'bytes',
                can_pick: false,
              }),
            ],
          },
        ],
      })
      const host = mountWork('/works/frieren-v01', seedFor(data))
      const firstRow = need(host, 'li.copy')
      expect(firstRow.querySelector('.copy-facts')?.textContent).toBe(
        `180 pages · height unknown · ${expected}`,
      )
      expect(
        host.querySelectorAll('li.copy')[1].querySelector('.copy-how')
          ?.textContent,
      ).toBe('Same bytes as the shown copy')
    },
  )

  it('draws radio accessibility attributes, omits radios on byte-duplicates and can_pick:false chapter copies, and clears an old chapter pick via Automatic', async () => {
    const edKey = 'en "raw"\\1'
    let picked: string | null = SHA_C
    const makeState = (): WorkCurationData =>
      baseCuration({
        editions: [
          {
            key: edKey,
            label: edKey,
            is_chapter_edition: false,
            matched: null,
            set: null,
            automatic: SHA_A,
            copies: [
              makeCopy({
                sha256: SHA_A,
                path: '/srv/en/01-v01a.cbz',
                pages: 1,
                shown: picked === null,
                shown_by: 'name',
                picked: picked === SHA_A,
                can_pick: true,
              }),
              makeCopy({
                sha256: SHA_A,
                path: '/srv/en/02-v01a-dup.cbz',
                pages: 1,
                shown: false,
                how: 'bytes',
                picked: false,
                can_pick: false,
              }),
              makeCopy({
                sha256: SHA_B,
                path: '/srv/en/03-v01b.cbz',
                pages: 180,
                shown: picked === SHA_B,
                how: 'content',
                pair: { id: 9, score: 0.96, accepted: false },
                picked: picked === SHA_B,
                can_pick: true,
              }),
              makeCopy({
                sha256: SHA_C,
                path: '/srv/en/04-ch001.cbz',
                pages: 20,
                shown: picked === SHA_C,
                shown_by: picked === SHA_C ? 'pick' : null,
                chapter: true,
                how: 'name',
                placed: { id: 44, c: 0.946 },
                placement: { kind: 'pages', pair_id: 44, c: 0.946 },
                picked: picked === SHA_C,
                can_pick: false,
                can_split: true,
                split_pair_id: 44,
              }),
            ],
          },
          {
            key: 'raw-ch',
            label: 'Raw chapters',
            is_chapter_edition: false,
            matched: null,
            set: null,
            automatic: SHA_D,
            copies: [
              makeCopy({
                sha256: SHA_D,
                path: '/srv/raw/ch001.cbz',
                pages: 24,
                shown: true,
                chapter: true,
                can_pick: false,
                placement: { kind: 'name' },
                can_undo_hand: true,
                hand_sha256: SHA_E,
              }),
            ],
          },
        ],
      })

    const sent: { method?: string; url: string; body?: unknown }[] = []
    vi.stubGlobal(
      'fetch',
      vi.fn((input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input)
        sent.push({
          method: init?.method,
          url,
          ...(init?.body ? { body: JSON.parse(String(init.body)) } : {}),
        })
        if (
          url === `/api/library/copies/${SHA_C}/pick` &&
          init?.method === 'DELETE'
        ) {
          picked = null
          return Promise.resolve(jsonResponse({ derive: {} }))
        }
        if (
          url === `/api/library/copies/${SHA_B}/pick` &&
          init?.method === 'POST'
        ) {
          picked = SHA_B
          return Promise.resolve(jsonResponse({ derive: {} }))
        }
        if (
          url === `/api/library/chapters/${SHA_E}/placement` &&
          init?.method === 'DELETE'
        ) {
          return Promise.resolve(jsonResponse({ derive: {} }))
        }
        if (url === '/api/library/works/frieren-v01/curation') {
          return Promise.resolve(jsonResponse(makeState()))
        }
        return Promise.resolve(new Response(null, { status: 404 }))
      }),
    )

    const host = mountWork('/works/frieren-v01', seedFor(makeState()))

    // Chapters-only volume edition holding no spare draws CopyList with "Chapters in raw-ch" and no radios.
    const rawEd = need(host, '.volume-edition[data-edition="raw-ch"]')
    expect(rawEd.querySelector('h3')?.textContent).toBe('Chapters in raw-ch')
    expect(rawEd.querySelector('input[type="radio"]')).toBeNull()
    expect(rawEd.textContent).toContain('Found by its name')

    // Undo hand placement on volume-spare chapter uses hand_sha256 and focuses .work-curation root.
    await flush(() =>
      need<HTMLButtonElement>(rawEd, 'button[name="undo-hand"]').click(),
    )
    await land()
    expect(
      sent.some(
        (r) =>
          r.method === 'DELETE' &&
          r.url === `/api/library/chapters/${SHA_E}/placement`,
      ),
    ).toBe(true)
    expect(document.activeElement).toBe(need(host, '.work-curation'))

    // Main edition: radio on v01a and v01b, NO radio on byte-dup or chapter copy (can_pick:false)!
    const enEd = need(
      host,
      `.volume-edition[data-edition="${CSS.escape(edKey)}"]`,
    )
    expect(
      enEd.querySelector('button[type="submit"], input[type="submit"]'),
    ).toBeNull()
    const rows = [...enEd.querySelectorAll('li.copy')]
    expect(rows).toHaveLength(4)
    expect(rows[0].querySelector('input[type="radio"]')).not.toBeNull()
    expect(rows[1].querySelector('input[type="radio"]')).toBeNull()
    expect(rows[2].querySelector('input[type="radio"]')).not.toBeNull()
    expect(rows[3].querySelector('input[type="radio"]')).toBeNull()
    expect(rows[2].querySelector('.copy-how')?.textContent).toBe(
      'Matched by content · 0.96',
    )
    expect(rows[2].querySelector('button[name="split"]')).toBeNull()
    expect(rows[3].querySelector('.copy-how')?.textContent).toBe(
      'Placed by its pages · 0.95',
    )

    const radioB = need<HTMLInputElement>(rows[2], 'input[type="radio"]')
    expect(radioB.getAttribute('aria-labelledby')).toMatch(/-path$/)
    expect(radioB.getAttribute('aria-describedby')).toMatch(/-facts .*-how$/)

    // Old chapter pick leaves Automatic unchecked; clicking Automatic drops SHA_C pick and keeps focus!
    const autoRadio = need<HTMLInputElement>(
      enEd,
      `input[data-choice="copies:${CSS.escape(edKey)}:automatic"]`,
    )
    expect(autoRadio.checked).toBe(false)
    act(() => autoRadio.focus())
    await flush(() => autoRadio.click())
    await land()
    expect(sent).toContainEqual({
      method: 'DELETE',
      url: `/api/library/copies/${SHA_C}/pick`,
    })
    expect(autoRadio.checked).toBe(true)
    expect(document.activeElement).toBe(autoRadio)
    expect(autoRadio.closest('label')?.textContent).toBe(
      'Automatic (picks 01-v01a)',
    )

    // Pick v01b -> sends POST with edition key holding quotes & backslash, keeps focus on radioB.
    act(() => radioB.focus())
    await flush(() => radioB.click())
    await land()
    expect(sent).toContainEqual({
      method: 'POST',
      url: `/api/library/copies/${SHA_B}/pick`,
      body: { work: 'frieren-v01', edition: edKey },
    })
    expect(radioB.checked).toBe(true)
    expect(document.activeElement).toBe(radioB)

    // Volume-spare chapter Split… inline confirm + Cancel restores focus.
    const chSplitBtn = need<HTMLButtonElement>(
      rows[3],
      'button[name="chapter-split"]',
    )
    await flush(() => chSplitBtn.click())
    expect(rows[3].querySelector('.split-confirm')).not.toBeNull()
    await flush(() =>
      need<HTMLButtonElement>(
        rows[3],
        'button[name="cancel-chapter-split"]',
      ).click(),
    )
    expect(rows[3].querySelector('.split-confirm')).toBeNull()
    expect(document.activeElement).toBe(chSplitBtn)
  })

  it('queues single-flight picks, handles 409 refusals cleanly, and drops queued picks invalidated by a Split', async () => {
    let stored: string | undefined
    let dropCopyOnNextRefresh = false
    let markAsChapterOnNextRefresh = false
    let lockSpareOnNextRefresh = false
    let splitDone = false
    const pickB = deferred<Response>()
    const pickA = deferred<Response>()
    const splitOut = deferred<Response>()
    let failB = true
    const calls: { method?: string; url: string; body?: unknown }[] = []

    const buildData = (): WorkCurationData =>
      baseCuration({
        editions: [
          {
            key: 'en',
            label: 'English',
            is_chapter_edition: false,
            matched: splitDone
              ? null
              : { id: 19, score: 0.94, accepted: false },
            set: null,
            automatic: SHA_A,
            copies: [
              makeCopy({
                sha256: SHA_A,
                path: '/srv/en/a.cbz',
                shown: stored === undefined || stored === SHA_A,
                picked: stored === SHA_A,
                can_pick: true,
              }),
              ...(dropCopyOnNextRefresh
                ? []
                : [
                    makeCopy({
                      sha256: SHA_B,
                      path: '/srv/en/b.cbz',
                      shown: stored === SHA_B,
                      picked: stored === SHA_B,
                      chapter: markAsChapterOnNextRefresh,
                      can_pick: !markAsChapterOnNextRefresh,
                    }),
                  ]),
              ...(dropCopyOnNextRefresh && lockSpareOnNextRefresh
                ? [
                    makeCopy({
                      sha256: SHA_C,
                      path: '/srv/en/c.cbz',
                      shown: false,
                      picked: false,
                      chapter: true,
                      can_pick: false,
                    }),
                  ]
                : lockSpareOnNextRefresh
                  ? []
                  : [
                      makeCopy({
                        sha256: SHA_C,
                        path: '/srv/en/c.cbz',
                        shown: stored === SHA_C,
                        picked: stored === SHA_C,
                        can_pick: true,
                      }),
                    ]),
            ],
          },
        ],
      })

    vi.stubGlobal(
      'fetch',
      vi.fn((input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input)
        calls.push({
          method: init?.method,
          url,
          ...(init?.body ? { body: JSON.parse(String(init.body)) } : {}),
        })
        if (url === '/api/library/works/frieren-v01/curation') {
          return Promise.resolve(jsonResponse(buildData()))
        }
        if (
          url === `/api/library/copies/${SHA_B}/pick` &&
          init?.method === 'POST'
        ) {
          if (failB) {
            return Promise.resolve(jsonResponse({ error: 'scan running' }, 409))
          }
          return pickB.promise
        }
        if (
          url === `/api/library/copies/${SHA_A}/pick` &&
          init?.method === 'POST'
        ) {
          return pickA.promise
        }
        if (
          url === `/api/library/copies/${SHA_C}/pick` &&
          init?.method === 'POST'
        ) {
          stored = SHA_C
          return Promise.resolve(jsonResponse({ derive: {} }))
        }
        if (
          url === '/api/library/matches/19/split' &&
          init?.method === 'POST'
        ) {
          splitDone = true
          return splitOut.promise
        }
        return Promise.resolve(new Response(null, { status: 404 }))
      }),
    )

    const host = mountWork('/works/frieren-v01', seedFor(buildData()))
    const auto = () =>
      need<HTMLInputElement>(host, 'input[data-choice="copies:en:automatic"]')
    const radioA = () =>
      need<HTMLInputElement>(host, `input[data-choice="copies:en:${SHA_A}"]`)
    const radioB = () =>
      need<HTMLInputElement>(host, `input[data-choice="copies:en:${SHA_B}"]`)
    const radioC = () =>
      need<HTMLInputElement>(host, `input[data-choice="copies:en:${SHA_C}"]`)

    // 1. Refused pick reverts group to stored Automatic and retries on next click.
    await flush(() => radioB().click())
    await land()
    expect(need(host, '[role="alert"]').textContent).toBe('scan running')
    expect(auto().checked).toBe(true)

    failB = false
    calls.length = 0
    await flush(() => radioB().click())
    const fieldset = need(host, 'fieldset.copies')
    expect(fieldset.getAttribute('aria-busy')).toBe('true')
    // While B is out, choose C then A -> coalesces to A, skips C!
    await flush(() => radioC().click())
    await flush(() => radioA().click())
    expect(calls.filter((c) => c.url.includes('/pick'))).toHaveLength(1)

    stored = SHA_B
    await flush(() => pickB.resolve(jsonResponse({ derive: {} })))
    await land()
    expect(
      calls.filter((c) => c.url.includes('/pick')).map((c) => c.url),
    ).toEqual([
      `/api/library/copies/${SHA_B}/pick`,
      `/api/library/copies/${SHA_A}/pick`,
    ])
    stored = SHA_A
    await flush(() => pickA.resolve(jsonResponse({ derive: {} })))
    await land()
    expect(radioA().checked).toBe(true)

    // 2. Choice queued while Split is out is dropped if copy turns chapter on refresh.
    await flush(() =>
      need<HTMLButtonElement>(host, 'button[name="split"]').click(),
    )
    await flush(() =>
      need<HTMLButtonElement>(host, 'button[name="confirm-split"]').click(),
    )
    markAsChapterOnNextRefresh = true
    await flush(() => radioB().click())
    await flush(() => splitOut.resolve(jsonResponse({ split: [19] })))
    await land()
    expect(
      calls.filter((c) => c.url === `/api/library/copies/${SHA_B}/pick`),
    ).toHaveLength(1)

    // Even if a later curation read offers B again, the dropped pick must not fire.
    markAsChapterOnNextRefresh = false
    await flush(
      () => void invalidateLibraryViews(workCurationRead('frieren-v01')),
    )
    await land()
    expect(
      calls.filter((c) => c.url === `/api/library/copies/${SHA_B}/pick`),
    ).toHaveLength(1)

    // 3. Choice queued while Split is out is dropped when copy disappears on refresh (even if later restored),
    //    and when remaining spare is non-pickable with no picked copy (digests.length < 2 && !picked).
    unmount(host)
    stored = undefined
    dropCopyOnNextRefresh = false
    lockSpareOnNextRefresh = false
    splitDone = false
    const splitDrop = deferred<Response>()
    const splitLock = deferred<Response>()
    let splitAttempt = 0
    calls.length = 0
    vi.stubGlobal(
      'fetch',
      vi.fn((input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input)
        calls.push({ method: init?.method, url })
        if (url === '/api/library/works/frieren-v01/curation') {
          return Promise.resolve(jsonResponse(buildData()))
        }
        if (
          url === '/api/library/matches/19/split' &&
          init?.method === 'POST'
        ) {
          splitAttempt += 1
          splitDone = true
          return splitAttempt === 1 ? splitDrop.promise : splitLock.promise
        }
        if (
          url === `/api/library/copies/${SHA_C}/pick` &&
          init?.method === 'POST'
        ) {
          stored = SHA_C
          return Promise.resolve(jsonResponse({ derive: {} }))
        }
        return Promise.resolve(new Response(null, { status: 404 }))
      }),
    )

    const hostDrop = mountWork('/works/frieren-v01', seedFor(buildData()))
    await flush(() =>
      need<HTMLButtonElement>(hostDrop, 'button[name="split"]').click(),
    )
    await flush(() =>
      need<HTMLButtonElement>(hostDrop, 'button[name="confirm-split"]').click(),
    )
    dropCopyOnNextRefresh = true
    await flush(() =>
      need<HTMLInputElement>(
        hostDrop,
        `input[data-choice="copies:en:${SHA_B}"]`,
      ).click(),
    )
    await flush(() => splitDrop.resolve(jsonResponse({ split: [19] })))
    await land()
    expect(
      calls.filter((c) => c.url === `/api/library/copies/${SHA_B}/pick`),
    ).toHaveLength(0)

    // Restoring B in a subsequent read must still not replay the dropped pick.
    dropCopyOnNextRefresh = false
    await flush(
      () => void invalidateLibraryViews(workCurationRead('frieren-v01')),
    )
    await land()
    expect(
      calls.filter((c) => c.url === `/api/library/copies/${SHA_B}/pick`),
    ).toHaveLength(0)

    // When Split reduces copies to one pickable + one unpickable spare (no picked copy), queued pick drops.
    unmount(hostDrop)
    splitDone = false
    dropCopyOnNextRefresh = false
    lockSpareOnNextRefresh = false
    const hostLock = mountWork('/works/frieren-v01', seedFor(buildData()))
    await flush(() =>
      need<HTMLButtonElement>(hostLock, 'button[name="split"]').click(),
    )
    await flush(() =>
      need<HTMLButtonElement>(hostLock, 'button[name="confirm-split"]').click(),
    )
    dropCopyOnNextRefresh = true
    lockSpareOnNextRefresh = true
    await flush(() =>
      need<HTMLInputElement>(
        hostLock,
        `input[data-choice="copies:en:${SHA_C}"]`,
      ).click(),
    )
    await flush(() => splitLock.resolve(jsonResponse({ split: [19] })))
    await land()
    expect(
      calls.filter((c) => c.url === `/api/library/copies/${SHA_C}/pick`),
    ).toHaveLength(0)

    // 4. Choice queued while Split is out sends once Split answers when copy remains offered.
    unmount(hostLock)
    dropCopyOnNextRefresh = false
    lockSpareOnNextRefresh = false
    const split2 = deferred<Response>()
    splitDone = false
    vi.stubGlobal(
      'fetch',
      vi.fn((input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input)
        calls.push({ method: init?.method, url })
        if (url === '/api/library/works/frieren-v01/curation') {
          return Promise.resolve(jsonResponse(buildData()))
        }
        if (
          url === '/api/library/matches/19/split' &&
          init?.method === 'POST'
        ) {
          splitDone = true
          return split2.promise
        }
        if (
          url === `/api/library/copies/${SHA_C}/pick` &&
          init?.method === 'POST'
        ) {
          stored = SHA_C
          return Promise.resolve(jsonResponse({ derive: {} }))
        }
        return Promise.resolve(new Response(null, { status: 404 }))
      }),
    )
    const host2 = mountWork('/works/frieren-v01', seedFor(buildData()))
    await flush(() =>
      need<HTMLButtonElement>(host2, 'button[name="split"]').click(),
    )
    await flush(() =>
      need<HTMLButtonElement>(host2, 'button[name="confirm-split"]').click(),
    )
    await flush(() =>
      need<HTMLInputElement>(
        host2,
        `input[data-choice="copies:en:${SHA_C}"]`,
      ).click(),
    )
    expect(
      calls.filter((c) => c.url === `/api/library/copies/${SHA_C}/pick`),
    ).toHaveLength(0)
    await flush(() => split2.resolve(jsonResponse({ split: [19] })))
    await land()
    expect(
      calls.filter((c) => c.url === `/api/library/copies/${SHA_C}/pick`),
    ).toHaveLength(1)
  })

  it('leaves focus where the person moved it inside .work-curation when a copy pick answer lands', async () => {
    let picked = false
    const pickDeferred = deferred<Response>()
    const refreshDeferred = deferred<Response>()
    const makeData = (): WorkCurationData =>
      baseCuration({
        editions: [
          {
            key: 'en',
            label: 'English',
            is_chapter_edition: false,
            matched: null,
            set: null,
            automatic: SHA_A,
            copies: [
              makeCopy({
                sha256: SHA_A,
                path: '/srv/en/a.cbz',
                shown: !picked,
                picked: false,
              }),
              makeCopy({
                sha256: SHA_B,
                path: '/srv/en/b.cbz',
                shown: picked,
                picked,
              }),
            ],
          },
        ],
      })

    vi.stubGlobal(
      'fetch',
      vi.fn((input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input)
        if (url === '/api/library/works/frieren-v01/curation') {
          return refreshDeferred.promise
        }
        if (
          url === `/api/library/copies/${SHA_B}/pick` &&
          init?.method === 'POST'
        ) {
          picked = true
          return pickDeferred.promise
        }
        return Promise.resolve(new Response(null, { status: 404 }))
      }),
    )

    const host = mountWork('/works/frieren-v01', seedFor(makeData()))
    const radioB = need<HTMLInputElement>(
      host,
      `input[data-choice="copies:en:${SHA_B}"]`,
    )
    const readLink = need<HTMLAnchorElement>(
      host,
      '.volume-edition[data-edition="en"] a.read-link',
    )

    act(() => radioB.focus())
    await flush(() => radioB.click())
    act(() => readLink.focus())
    expect(document.activeElement).toBe(readLink)

    await flush(() => pickDeferred.resolve(jsonResponse({ derive: {} })))
    expect(document.activeElement).toBe(readLink)
    await flush(() => refreshDeferred.resolve(jsonResponse(makeData())))
    expect(document.activeElement).toBe(readLink)
    expect(
      need<HTMLInputElement>(host, `input[data-choice="copies:en:${SHA_B}"]`)
        .checked,
    ).toBe(true)
  })

  it('draws a book’s copy-edition set alongside volume copies, omits radio on chapter member, picks by edition, and unpicks via Automatic', async () => {
    let pickedEdition: string | null = 'en (2)'
    const makeData = (): WorkCurationData =>
      baseCuration({
        slug: 'book-sets',
        title: 'Book With Sets',
        volume: null,
        series: null,
        editions: [
          {
            key: 'en',
            label: 'en',
            is_chapter_edition: false,
            matched: null,
            set: {
              key: 'en',
              sha256: SHA_A,
              picked: pickedEdition === 'en',
              chapter: false,
              path: '/srv/sets/en-1.cbz',
              pages: 100,
              height: 1500,
              how: 'name',
              pair: null,
            },
            automatic: SHA_A,
          },
          {
            key: 'en (2)',
            label: 'en (2)',
            is_chapter_edition: false,
            matched: null,
            set: {
              key: 'en',
              sha256: SHA_B,
              picked: pickedEdition === 'en (2)',
              chapter: false,
              path: '/srv/sets/en-2.cbz',
              pages: 102,
              height: 1550,
              how: 'bytes',
              pair: null,
            },
            automatic: null,
          },
          {
            key: 'en (3)',
            label: 'en (3)',
            is_chapter_edition: false,
            matched: null,
            set: {
              key: 'en',
              sha256: SHA_C,
              picked: false,
              chapter: true,
              path: '/srv/sets/en-ch.cbz',
              pages: 20,
              height: 1400,
              how: 'content',
              pair: null,
            },
            automatic: null,
          },
        ],
      })

    const sent: { method?: string; url: string; body?: unknown }[] = []
    vi.stubGlobal(
      'fetch',
      vi.fn((input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input)
        sent.push({
          method: init?.method,
          url,
          ...(init?.body ? { body: JSON.parse(String(init.body)) } : {}),
        })
        if (url === '/api/library/works/book-sets/curation') {
          return Promise.resolve(jsonResponse(makeData()))
        }
        if (
          url === `/api/library/copies/${SHA_B}/pick` &&
          init?.method === 'DELETE'
        ) {
          pickedEdition = null
          return Promise.resolve(jsonResponse({ derive: {} }))
        }
        if (
          url === `/api/library/copies/${SHA_A}/pick` &&
          init?.method === 'POST'
        ) {
          pickedEdition = 'en'
          return Promise.resolve(jsonResponse({ derive: {} }))
        }
        return Promise.resolve(new Response(null, { status: 404 }))
      }),
    )

    const host = mountWork('/works/book-sets', seedFor(makeData()))
    const setRows = [...host.querySelectorAll('fieldset.copies li.copy')]
    expect(setRows).toHaveLength(3)
    expect(setRows[0].querySelector('input[type="radio"]')).not.toBeNull()
    expect(setRows[1].querySelector('input[type="radio"]')).not.toBeNull()
    // Chapter member in copy set offers no pick radio.
    expect(setRows[2].querySelector('input[type="radio"]')).toBeNull()
    expect(setRows[1].querySelector('.copy-how')?.textContent).toBe(
      'Same bytes as the shown copy',
    )
    expect(setRows[2].querySelector('.copy-how')?.textContent).toBe(
      'Came in with its set',
    )

    // Automatic unpicks SHA_B; picking en sends POST SHA_A with edition 'en'.
    const autoRadio = need<HTMLInputElement>(
      host,
      'input[data-choice="set:en:automatic"]',
    )
    await flush(() => autoRadio.click())
    await land()
    expect(sent).toContainEqual({
      method: 'DELETE',
      url: `/api/library/copies/${SHA_B}/pick`,
    })
    expect(autoRadio.checked).toBe(true)

    const radioEn = need<HTMLInputElement>(
      host,
      `input[data-choice="set:en:${SHA_A}"]`,
    )
    await flush(() => radioEn.click())
    await land()
    expect(sent).toContainEqual({
      method: 'POST',
      url: `/api/library/copies/${SHA_A}/pick`,
      body: { work: 'book-sets', edition: 'en' },
    })
    expect(radioEn.checked).toBe(true)
  })

  it('preserves the refusal banner and drops queued cross-group picks when an in-flight pick fails', async () => {
    const pickB = deferred<Response>()
    let rawPicked: string | null = null
    const pickCalls: string[] = []

    const buildData = (): WorkCurationData =>
      baseCuration({
        editions: [
          {
            key: 'en',
            label: 'English',
            is_chapter_edition: false,
            matched: null,
            set: null,
            automatic: SHA_A,
            copies: [
              makeCopy({
                sha256: SHA_A,
                path: '/srv/en/a.cbz',
                shown: true,
                picked: false,
              }),
              makeCopy({
                sha256: SHA_B,
                path: '/srv/en/b.cbz',
                shown: false,
                picked: false,
              }),
            ],
          },
          {
            key: 'raw',
            label: 'Raw',
            is_chapter_edition: false,
            matched: null,
            set: null,
            automatic: SHA_C,
            copies: [
              makeCopy({
                sha256: SHA_C,
                path: '/srv/raw/c.cbz',
                shown: rawPicked !== SHA_D,
                picked: false,
              }),
              makeCopy({
                sha256: SHA_D,
                path: '/srv/raw/d.cbz',
                shown: rawPicked === SHA_D,
                picked: rawPicked === SHA_D,
              }),
            ],
          },
        ],
      })

    vi.stubGlobal(
      'fetch',
      vi.fn((input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input)
        if (url === '/api/library/works/frieren-v01/curation') {
          return Promise.resolve(jsonResponse(buildData()))
        }
        if (
          url === `/api/library/copies/${SHA_B}/pick` &&
          init?.method === 'POST'
        ) {
          pickCalls.push(SHA_B)
          return pickB.promise
        }
        if (
          url === `/api/library/copies/${SHA_D}/pick` &&
          init?.method === 'POST'
        ) {
          pickCalls.push(SHA_D)
          rawPicked = SHA_D
          return Promise.resolve(jsonResponse({ derive: {} }))
        }
        return Promise.resolve(new Response(null, { status: 404 }))
      }),
    )

    const host = mountWork('/works/frieren-v01', seedFor(buildData()))
    const radioB = () =>
      need<HTMLInputElement>(host, `input[data-choice="copies:en:${SHA_B}"]`)
    const radioD = () =>
      need<HTMLInputElement>(host, `input[data-choice="copies:raw:${SHA_D}"]`)
    const rawAuto = () =>
      need<HTMLInputElement>(host, 'input[data-choice="copies:raw:automatic"]')

    // Start a pick in `en`, then queue a pick in `raw` while the first is in flight.
    await flush(() => radioB().click())
    await flush(() => radioD().click())
    expect(pickCalls).toEqual([SHA_B])

    // When `en` fails, the refusal must stay visible and `raw`'s queued pick must not drain.
    await flush(() =>
      pickB.resolve(jsonResponse({ error: 'scan running' }, 409)),
    )
    await land()

    expect(need(host, '[role="alert"]').textContent).toBe('scan running')
    expect(pickCalls).toEqual([SHA_B])
    expect(rawAuto().checked).toBe(true)
    expect(radioD().checked).toBe(false)

    // Subsequent picks still work cleanly after the failed flight.
    await flush(() => radioD().click())
    await land()
    expect(pickCalls).toEqual([SHA_B, SHA_D])
    expect(host.querySelector('[role="alert"]')).toBeNull()
    expect(radioD().checked).toBe(true)
  })
})

describe('WorkCuration chapters, chapter Split…, Put in a volume…, and chapter picks', () => {
  it('renders chapter placement provenance badges, handles chapter Split… confirmation/Undo, and distinguishes chapter vs volume Kept apart', async () => {
    let split = false
    const splitDeferred = deferred<Response>()
    const undoDeferred = deferred<Response>()
    const sent: { method?: string; url: string }[] = []

    const makeData = (): WorkCurationData =>
      baseCuration({
        editions: [
          {
            key: 'raw-main',
            label: 'Raw',
            is_chapter_edition: true,
            matched: null,
            set: null,
            automatic: null,
            chapters: split
              ? []
              : [
                  makeChapter({
                    sha256: SHA_A,
                    path: '/srv/raw/ch001.cbz',
                    chapter_label: 'Chapter 1',
                    placement: { kind: 'pages', pair_id: 51, c: 0.954 },
                    can_split: true,
                    split_pair_id: 51,
                    spares: [
                      {
                        sha256: SHA_B,
                        path: '/srv/raw/ch001-alt.cbz',
                        pages: 20,
                        height: 1400,
                        how: 'name',
                        pair: null,
                        placed: { id: 52, c: 0.931 },
                        picked: false,
                        can_pick: false,
                      },
                    ],
                  }),
                  makeChapter({
                    sha256: SHA_C,
                    path: '/srv/raw/ch002.cbz',
                    chapter_label: 'Chapter 2',
                    placement: { kind: 'copy_anchor', pair_id: 53, c: 0.916 },
                    can_split: true,
                    split_pair_id: 53,
                  }),
                  makeChapter({
                    sha256: SHA_D,
                    path: '/srv/raw/ch003.cbz',
                    chapter_label: 'Chapter 3',
                    placement: { kind: 'hand', series: 'Frieren', volume: 1 },
                    can_undo_hand: true,
                    hand_sha256: SHA_E,
                  }),
                  makeChapter({
                    sha256: SHA_F,
                    path: '/srv/raw/ch004.cbz',
                    chapter_label: 'Chapter 4',
                    placement: { kind: 'name' },
                  }),
                ],
          },
        ],
        kept_apart: split
          ? [
              {
                kind: 'chapter',
                id: 51,
                split: 51,
                chapter_sha256: SHA_A,
                chapter_path: '/srv/raw/ch001.cbz',
                series: 'Frieren',
                volume: null,
                volume_end: null,
                slug: 'frieren-chapters',
                is_volume_side: true,
              },
            ]
          : [],
      })

    vi.stubGlobal(
      'fetch',
      vi.fn((input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input)
        sent.push({ method: init?.method, url })
        if (url === '/api/library/works/frieren-v01/curation') {
          return Promise.resolve(jsonResponse(makeData()))
        }
        if (
          url === '/api/library/chapter-matches/51/split' &&
          init?.method === 'POST'
        ) {
          split = true
          return splitDeferred.promise
        }
        if (
          url === '/api/library/chapter-matches/51/split' &&
          init?.method === 'DELETE'
        ) {
          split = false
          return undoDeferred.promise
        }
        return Promise.resolve(new Response(null, { status: 404 }))
      }),
    )

    const host = mountWork('/works/frieren-v01', seedFor(makeData()))
    holdTheClock()

    expect(need(host, '.chapter-edition-title').textContent).toBe(
      'Raw (raw-main)',
    )

    const badges = [...host.querySelectorAll('.chapter-placement')].map(
      (el) => [el.getAttribute('data-kind'), el.textContent],
    )
    expect(badges).toEqual([
      ['pages', 'Placed by its pages · 0.95'],
      ['copy_anchor', 'Placed by its pages · 0.92'],
      ['hand', 'Placed by hand'],
      ['name', 'Found by its name'],
    ])

    // Non-pickable chapter spare (can_pick:false) renders CopyList with NO radio.
    const ch1Row = host.querySelectorAll('li.chapter-row')[0]
    expect(
      ch1Row.querySelector('.chapter-copies input[type="radio"]'),
    ).toBeNull()
    expect(ch1Row.querySelector('.chapter-copies .copy-how')?.textContent).toBe(
      'Placed by its pages · 0.93',
    )

    // Clicking Split… opens confirmation (spares wordings) and sends nothing until confirmed.
    const ch1Split = need<HTMLButtonElement>(
      ch1Row,
      'button[name="chapter-split"][data-pair="51"]',
    )
    await flush(() => ch1Split.click())
    expect(sent).toEqual([])
    const confirmBox = need(ch1Row, '.split-confirm')
    expect(confirmBox.getAttribute('aria-label')).toBe(
      'Split Chapter 1 off this volume',
    )
    expect(confirmBox.querySelector('p')?.textContent).toContain(
      'This chapter and any linked copies go back to their chapter entry',
    )
    await flush(() =>
      need<HTMLButtonElement>(
        ch1Row,
        'button[name="cancel-chapter-split"]',
      ).click(),
    )
    expect(ch1Row.querySelector('.split-confirm')).toBeNull()
    expect(document.activeElement).toBe(ch1Split)

    // Single-copy chapter Split… uses singular wording.
    const ch2Row = host.querySelectorAll('li.chapter-row')[1]
    await flush(() =>
      need<HTMLButtonElement>(
        ch2Row,
        'button[name="chapter-split"][data-pair="53"]',
      ).click(),
    )
    expect(ch2Row.querySelector('.split-confirm p')?.textContent).toContain(
      'It goes back to its chapter entry',
    )

    // Confirm Chapter 1 split -> POST /api/library/chapter-matches/51/split, "Splitting…" after WAIT_DRAWN_AFTER_MS.
    await flush(() => ch1Split.click())
    const confirmSplit = need<HTMLButtonElement>(
      ch1Row,
      'button[name="confirm-chapter-split"]',
    )
    await flush(() => confirmSplit.click())
    pass(WAIT_DRAWN_AFTER_MS)
    expect(confirmSplit.textContent).toBe('Splitting…')
    await flush(() => splitDeferred.resolve(jsonResponse({ split: [51] })))
    await land()

    expect(sent).toContainEqual({
      method: 'POST',
      url: '/api/library/chapter-matches/51/split',
    })
    const undoChSplit = need<HTMLButtonElement>(
      host,
      'button[name="undo-chapter-split"][data-pair="51"]',
    )
    expect(document.activeElement).toBe(undoChSplit)

    // Undo chapter Kept apart -> calls DELETE /api/library/chapter-matches/51/split (not /matches/51/split!)
    await flush(() => undoChSplit.click())
    pass(WAIT_DRAWN_AFTER_MS)
    expect(undoChSplit.textContent).toBe('Undoing…')
    await flush(() => undoDeferred.resolve(jsonResponse({ derive: {} })))
    await land()

    expect(sent).toContainEqual({
      method: 'DELETE',
      url: '/api/library/chapter-matches/51/split',
    })
    expect(sent.some((r) => r.url === '/api/library/matches/51/split')).toBe(
      false,
    )
    expect(document.activeElement).toBe(
      need(host, 'button[name="chapter-split"][data-pair="51"]'),
    )
  })

  it('places chapters into same-series or other-series volumes via canonical sort_title, undoes hand placement with hand_sha256, and draws retired 404 screen', async () => {
    let stage: 'entry' | 'placed' | 'retired' = 'entry'
    const sent: { method?: string; url: string; body?: unknown }[] = []
    const targets = [
      {
        series: 'frieren-sort-key',
        series_label: 'Frieren',
        volume: 1,
        title: 'Frieren v01',
        slug: 'frieren-v01',
        same_series: true,
      },
      {
        series: 'spin-off-sort-key',
        series_label: 'Spin-off',
        volume: 2,
        title: 'Spin-off v02',
        slug: 'spinoff-v02',
        same_series: false,
      },
    ]

    const makeData = (): WorkCurationData =>
      baseCuration({
        slug: 'frieren-chapters',
        title: 'Frieren Chapters',
        volume: null,
        chapter_entry: true,
        series: { id: 3, title: 'Frieren' },
        target_volumes: targets,
        editions: [
          {
            key: 'raw',
            label: 'raw',
            is_chapter_edition: true,
            matched: null,
            set: null,
            automatic: null,
            chapters:
              stage === 'entry'
                ? [
                    makeChapter({
                      sha256: SHA_A,
                      path: '/srv/raw/ch001.cbz',
                      chapter_label: 'Chapter 1',
                      placement: null,
                    }),
                  ]
                : [
                    makeChapter({
                      sha256: SHA_A,
                      path: '/srv/raw/ch001.cbz',
                      chapter_label: 'Chapter 1',
                      placement: {
                        kind: 'hand',
                        series: 'frieren-sort-key',
                        volume: 1,
                      },
                      can_undo_hand: true,
                      hand_sha256: SHA_B,
                    }),
                  ],
          },
        ],
      })

    const undoDeferred = deferred<Response>()
    vi.stubGlobal(
      'fetch',
      vi.fn((input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input)
        sent.push({
          method: init?.method,
          url,
          ...(init?.body ? { body: JSON.parse(String(init.body)) } : {}),
        })
        if (url === '/api/library/works/frieren-chapters/curation') {
          if (stage === 'retired') {
            return Promise.resolve(
              new Response('there is no work frieren-chapters', {
                status: 404,
              }),
            )
          }
          return Promise.resolve(jsonResponse(makeData()))
        }
        if (
          url === `/api/library/chapters/${SHA_A}/placement` &&
          init?.method === 'PUT'
        ) {
          stage = 'placed'
          return Promise.resolve(jsonResponse({ derive: {} }))
        }
        if (
          url === `/api/library/chapters/${SHA_B}/placement` &&
          init?.method === 'DELETE'
        ) {
          stage = 'entry'
          return undoDeferred.promise
        }
        if (
          url === `/api/library/chapters/${SHA_B}/placement` &&
          init?.method === 'PUT'
        ) {
          stage = 'retired'
          return Promise.resolve(jsonResponse({ derive: {} }))
        }
        return Promise.resolve(new Response(null, { status: 404 }))
      }),
    )

    const host = mountWork('/works/frieren-chapters', seedFor(makeData()))
    holdTheClock()

    // Unplaced chapter in entry has no .chapter-placement badge.
    expect(host.querySelector('.chapter-placement')).toBeNull()

    // Open Put in a volume… -> check grouped listbox, Cancel focus return, confirm guard when empty.
    const putBtn = need<HTMLButtonElement>(host, 'button[name="put-in-volume"]')
    await flush(() => putBtn.click())
    const groupLabels = [
      ...host.querySelectorAll('.placement-picker [role="group"]'),
    ].map((g) => {
      const id = g.getAttribute('aria-labelledby')
      return id ? (document.getElementById(id)?.textContent ?? '') : ''
    })
    expect(groupLabels).toEqual(['Frieren', 'Other series'])
    // Confirm while no target selected does nothing.
    await flush(() =>
      need<HTMLButtonElement>(host, 'button[name="confirm-placement"]').click(),
    )
    expect(sent).toEqual([])
    await flush(() =>
      need<HTMLButtonElement>(host, 'button[name="cancel-placement"]').click(),
    )
    expect(host.querySelector('.placement-picker')).toBeNull()
    expect(document.activeElement).toBe(putBtn)

    // Reopen, pick same-series target -> sends canonical sort_title.
    await flush(() => putBtn.click())
    need<HTMLInputElement>(host, '.placement-picker input[role="combobox"]')
    await flush(() => chooseTargetOption(host, 'v01 — Frieren v01'))
    await flush(() =>
      need<HTMLButtonElement>(host, 'button[name="confirm-placement"]').click(),
    )
    await land()
    expect(sent).toContainEqual({
      method: 'PUT',
      url: `/api/library/chapters/${SHA_A}/placement`,
      body: { series: 'frieren-sort-key', volume: 1 },
    })

    // Now placed by hand with hand_sha256: SHA_B; Undo uses SHA_B and shows Undoing….
    const undoHand = need<HTMLButtonElement>(
      host,
      `button[name="undo-hand"][data-sha="${SHA_B}"]`,
    )
    await flush(() => undoHand.click())
    pass(WAIT_DRAWN_AFTER_MS)
    expect(undoHand.textContent).toBe('Undoing…')
    await flush(() => undoDeferred.resolve(jsonResponse({ derive: {} })))
    await land()
    expect(sent).toContainEqual({
      method: 'DELETE',
      url: `/api/library/chapters/${SHA_B}/placement`,
    })

    // Move to Spin-off v02 (other series) -> 404 refresh renders .work-curation-retired and focuses it.
    unmount(host)
    stage = 'placed'
    const hostRetire = mountWork('/works/frieren-chapters', seedFor(makeData()))
    await flush(() =>
      need<HTMLButtonElement>(
        hostRetire,
        'button[name="put-in-volume"]',
      ).click(),
    )
    need<HTMLInputElement>(
      hostRetire,
      '.placement-picker input[role="combobox"]',
    )
    await flush(() =>
      chooseTargetOption(hostRetire, 'Spin-off · v02 — Spin-off v02'),
    )
    await flush(() =>
      need<HTMLButtonElement>(
        hostRetire,
        'button[name="confirm-placement"]',
      ).click(),
    )
    await land()

    const retiredBox = need(hostRetire, '.work-curation-retired')
    expect(retiredBox.querySelector('h1')?.textContent).toBe(
      'All chapters moved',
    )
    expect(retiredBox.textContent).toContain('No chapters remain in this entry')
    expect(retiredBox.textContent).toContain('Spin-off v02')
    expect(retiredBox.textContent).toContain('Back to Frieren')
    expect(document.activeElement).toBe(retiredBox)
  })

  it('retires a non-entry volume when its last chapter moves out, and handles chapter copy picks & queued drop', async () => {
    let picked: string | null = SHA_A
    let sparesRemoved = false
    const splitDeferred = deferred<Response>()
    const sent: { method?: string; url: string; body?: unknown }[] = []

    const makeData = (): WorkCurationData =>
      baseCuration({
        slug: 'frieren-v01',
        chapter_entry: false,
        series: null,
        target_volumes: [
          {
            series: 'Frieren',
            series_label: 'Frieren',
            volume: 2,
            title: 'Frieren v02',
            slug: 'frieren-v02',
            same_series: false,
          },
        ],
        editions: [
          {
            key: 'raw',
            label: 'raw',
            is_chapter_edition: true,
            matched: null,
            set: null,
            automatic: null,
            chapters: [
              makeChapter({
                sha256: picked === SHA_B ? SHA_B : SHA_A,
                path:
                  picked === SHA_B
                    ? '/srv/raw/ch001-b.cbz'
                    : '/srv/raw/ch001-a.cbz',
                chapter_label: 'Chapter 1',
                picked: picked !== null,
                shown_by: picked !== null ? 'pick' : 'name',
                placement: { kind: 'pages', pair_id: 70, c: 0.95 },
                can_split: true,
                split_pair_id: 70,
                spares: sparesRemoved
                  ? []
                  : [
                      {
                        sha256: picked === SHA_B ? SHA_A : SHA_B,
                        path:
                          picked === SHA_B
                            ? '/srv/raw/ch001-a.cbz'
                            : '/srv/raw/ch001-b.cbz',
                        pages: 20,
                        height: 1400,
                        how: 'name',
                        pair: null,
                        placed: null,
                        picked: false,
                        can_pick: true,
                      },
                      {
                        sha256: SHA_C,
                        path: '/srv/raw/ch001-c-locked.cbz',
                        pages: 20,
                        height: 1400,
                        how: 'name',
                        pair: null,
                        placed: null,
                        picked: false,
                        can_pick: false,
                      },
                    ],
              }),
            ],
          },
        ],
      })

    let retire404 = false
    vi.stubGlobal(
      'fetch',
      vi.fn((input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input)
        sent.push({
          method: init?.method,
          url,
          ...(init?.body ? { body: JSON.parse(String(init.body)) } : {}),
        })
        if (url === '/api/library/works/frieren-v01/curation') {
          return retire404
            ? Promise.resolve(new Response('not found', { status: 404 }))
            : Promise.resolve(jsonResponse(makeData()))
        }
        if (
          url === `/api/library/copies/${SHA_A}/pick` &&
          init?.method === 'DELETE'
        ) {
          picked = null
          return Promise.resolve(jsonResponse({ derive: {} }))
        }
        if (
          url === `/api/library/copies/${SHA_B}/pick` &&
          init?.method === 'POST'
        ) {
          picked = SHA_B
          return Promise.resolve(jsonResponse({ derive: {} }))
        }
        if (
          url === '/api/library/chapter-matches/70/split' &&
          init?.method === 'POST'
        ) {
          sparesRemoved = true
          return splitDeferred.promise
        }
        if (
          url === `/api/library/chapters/${SHA_B}/placement` &&
          init?.method === 'PUT'
        ) {
          retire404 = true
          return Promise.resolve(jsonResponse({ derive: {} }))
        }
        return Promise.resolve(new Response(null, { status: 404 }))
      }),
    )

    const host = mountWork('/works/frieren-v01', seedFor(makeData()))
    const chCopies = need(host, '.chapter-copies')
    const rows = [...chCopies.querySelectorAll('li.copy')]
    expect(rows).toHaveLength(3)
    expect(rows[0].querySelector('input[type="radio"]')).not.toBeNull()
    expect(rows[1].querySelector('input[type="radio"]')).not.toBeNull()
    // Locked spare (can_pick:false) has NO radio.
    expect(rows[2].querySelector('input[type="radio"]')).toBeNull()

    // Automatic drops SHA_A pick; picking SHA_B sends POST with edition 'raw'.
    await flush(() =>
      need<HTMLInputElement>(
        chCopies,
        `input[data-choice="chapter:raw:${SHA_A}:automatic"]`,
      ).click(),
    )
    await land()
    expect(sent).toContainEqual({
      method: 'DELETE',
      url: `/api/library/copies/${SHA_A}/pick`,
    })

    await flush(() =>
      need<HTMLInputElement>(
        chCopies,
        `input[data-choice="chapter:raw:${SHA_A}:${SHA_B}"]`,
      ).click(),
    )
    await land()
    expect(sent).toContainEqual({
      method: 'POST',
      url: `/api/library/copies/${SHA_B}/pick`,
      body: { work: 'frieren-v01', edition: 'raw' },
    })

    // Queue a chapter pick behind an in-flight chapter Split whose refresh drops spares -> dropped cleanly.
    await flush(() =>
      need<HTMLButtonElement>(host, 'button[name="chapter-split"]').click(),
    )
    await flush(() =>
      need<HTMLButtonElement>(
        host,
        'button[name="confirm-chapter-split"]',
      ).click(),
    )
    await flush(() =>
      need<HTMLInputElement>(
        host,
        `input[data-choice="chapter:raw:${SHA_A}:${SHA_A}"]`,
      ).click(),
    )
    await flush(() => splitDeferred.resolve(jsonResponse({ split: [70] })))
    await land()
    expect(
      sent.some(
        (r) =>
          r.url === `/api/library/copies/${SHA_A}/pick` && r.method === 'POST',
      ),
    ).toBe(false)

    // Move remaining chapter out -> non-entry 404 retirement message without series back link.
    await flush(() =>
      need<HTMLButtonElement>(host, 'button[name="put-in-volume"]').click(),
    )
    need<HTMLInputElement>(host, '.placement-picker input[role="combobox"]')
    await flush(() => chooseTargetOption(host, 'Frieren · v02 — Frieren v02'))
    await flush(() =>
      need<HTMLButtonElement>(host, 'button[name="confirm-placement"]').click(),
    )
    await land()
    const retiredBox = need(host, '.work-curation-retired')
    expect(retiredBox.textContent).toContain('No files remain in this work')
    expect(retiredBox.textContent).not.toContain('Back to')
  })

  it('filters target volumes live in the ARIA combobox, clears targetSlug on edit, supports keyboard navigation, and closes on Escape without losing state', async () => {
    const targets = [
      {
        series: 'spin-off-sort',
        series_label: 'Spin-off',
        volume: 2,
        title: 'Side Quest',
        slug: 'spinoff-v02',
        same_series: false,
      },
      {
        series: 'frieren-sort',
        series_label: 'Frieren',
        volume: 1,
        title: 'Journey Starts',
        slug: 'frieren-v01',
        same_series: true,
      },
      {
        series: 'frieren-sort',
        series_label: 'Frieren',
        volume: 3,
        title: 'Northern Plateau',
        slug: 'frieren-v03',
        same_series: true,
      },
    ]
    const data = baseCuration({
      slug: 'frieren-chapters',
      title: 'Frieren Chapters',
      volume: null,
      chapter_entry: true,
      series: { id: 3, title: 'Frieren' },
      target_volumes: targets,
      editions: [
        {
          key: 'raw',
          label: 'raw',
          is_chapter_edition: true,
          matched: null,
          set: null,
          automatic: null,
          chapters: [
            makeChapter({
              sha256: SHA_A,
              path: '/srv/raw/ch001.cbz',
              chapter_label: 'Chapter 1',
              placement: null,
            }),
          ],
        },
      ],
    })
    const sent: { method?: string; url: string; body?: unknown }[] = []
    vi.stubGlobal(
      'fetch',
      vi.fn((input: RequestInfo | URL, init?: RequestInit) => {
        sent.push({
          method: init?.method,
          url: String(input),
          ...(init?.body ? { body: JSON.parse(String(init.body)) } : {}),
        })
        return Promise.resolve(jsonResponse({ derive: {} }))
      }),
    )

    const host = mountWork('/works/frieren-chapters', seedFor(data))
    const putBtn = need<HTMLButtonElement>(host, 'button[name="put-in-volume"]')
    await flush(() => putBtn.click())

    const combobox = need<HTMLInputElement>(
      host,
      '.placement-picker input[role="combobox"]',
    )
    const confirmBtn = need<HTMLButtonElement>(
      host,
      'button[name="confirm-placement"]',
    )
    const listboxId = combobox.getAttribute('aria-controls')
    expect(listboxId).toBeTruthy()
    expect(combobox.getAttribute('aria-autocomplete')).toBe('list')
    expect(combobox.getAttribute('aria-expanded')).toBe('true')
    expect(document.activeElement).toBe(combobox)

    // Same-series group renders ahead of Other series even though API sent other-series first.
    const groups = [
      ...host.querySelectorAll('.placement-picker [role="group"]'),
    ]
    expect(
      groups.map((g) => {
        const labelId = g.getAttribute('aria-labelledby')
        return labelId ? document.getElementById(labelId)?.textContent : null
      }),
    ).toEqual(['Frieren', 'Other series'])
    expect(optionTexts(host)).toEqual([
      'v01 — Journey Starts',
      'v03 — Northern Plateau',
      'Spin-off · v02 — Side Quest',
    ])

    // Multi-token live filtering keeps matching option and supports ArrowDown + Enter.
    await act(async () => {
      setInputValue(combobox, 'frieren 3')
    })
    expect(optionTexts(host)).toEqual(['v03 — Northern Plateau'])
    expect(holdOf(confirmBtn)).toBe('held')

    await act(async () => {
      pressKey(combobox, 'ArrowDown')
    })
    const activeId = combobox.getAttribute('aria-activedescendant')
    expect(activeId).toBeTruthy()
    expect(document.getElementById(activeId!)?.textContent).toBe(
      'v03 — Northern Plateau',
    )

    await act(async () => {
      pressKey(combobox, 'Enter')
    })
    expect(combobox.value).toBe('v03 — Northern Plateau')
    expect(combobox.getAttribute('aria-expanded')).toBe('false')
    expect(combobox.getAttribute('aria-controls')).toBeNull()
    expect(host.querySelector('[role="listbox"]')).toBeNull()
    expect(holdOf(confirmBtn)).toBe('free')

    // Reopening while selected shows all options (not filtered out by `—`).
    await act(async () => {
      combobox.click()
    })
    expect(optionTexts(host)).toHaveLength(3)
    const selectedOpt = [...host.querySelectorAll('[role="option"]')].find(
      (el) => el.getAttribute('aria-selected') === 'true',
    )
    expect(selectedOpt?.textContent).toBe('v03 — Northern Plateau')

    // Escape closes the open listbox without losing input text or targetSlug.
    await act(async () => {
      pressKey(combobox, 'Escape')
    })
    expect(combobox.getAttribute('aria-expanded')).toBe('false')
    expect(combobox.getAttribute('aria-controls')).toBeNull()
    expect(combobox.value).toBe('v03 — Northern Plateau')
    expect(holdOf(confirmBtn)).toBe('free')

    // Typing after selection clears targetSlug and disables Put in volume.
    await act(async () => {
      setInputValue(combobox, 'zzz-no-match')
    })
    expect(combobox.getAttribute('aria-expanded')).toBe('true')
    expect(optionTexts(host)).toEqual([])
    expect(host.querySelector('[role="listbox"]')?.textContent).toContain(
      'No matching volumes',
    )
    expect(holdOf(confirmBtn)).toBe('held')
    await flush(() => confirmBtn.click())
    expect(sent).toEqual([])

    // Clearing the query and navigating with End / Home / ArrowUp selects the expected option.
    await act(async () => {
      setInputValue(combobox, '')
    })
    expect(optionTexts(host)).toHaveLength(3)
    await act(async () => {
      pressKey(combobox, 'End')
    })
    expect(
      document.getElementById(combobox.getAttribute('aria-activedescendant')!)
        ?.textContent,
    ).toBe('Spin-off · v02 — Side Quest')
    await act(async () => {
      pressKey(combobox, 'ArrowDown')
    })
    expect(
      document.getElementById(combobox.getAttribute('aria-activedescendant')!)
        ?.textContent,
    ).toBe('v01 — Journey Starts')
    await act(async () => {
      pressKey(combobox, 'Home')
    })
    expect(
      document.getElementById(combobox.getAttribute('aria-activedescendant')!)
        ?.textContent,
    ).toBe('v01 — Journey Starts')
    await act(async () => {
      pressKey(combobox, 'ArrowUp')
    })
    expect(
      document.getElementById(combobox.getAttribute('aria-activedescendant')!)
        ?.textContent,
    ).toBe('Spin-off · v02 — Side Quest')
    await act(async () => {
      pressKey(combobox, 'Enter')
    })
    expect(combobox.value).toBe('Spin-off · v02 — Side Quest')
    expect(holdOf(confirmBtn)).toBe('free')

    // Option keydown (Enter / Space) picks the option and returns focus to the combobox input.
    await act(async () => {
      combobox.click()
    })
    const firstOpt = need<HTMLElement>(host, '[role="option"]')
    await act(async () => {
      firstOpt.focus()
      pressKey(firstOpt, 'Enter')
    })
    expect(combobox.value).toBe('v01 — Journey Starts')
    expect(document.activeElement).toBe(combobox)
    await act(async () => {
      combobox.click()
    })
    const secondOpt = host.querySelectorAll<HTMLElement>('[role="option"]')[1]
    expect(secondOpt).toBeDefined()
    await act(async () => {
      secondOpt!.focus()
      pressKey(secondOpt!, ' ')
    })
    expect(combobox.value).toBe('v03 — Northern Plateau')
    expect(document.activeElement).toBe(combobox)

    // Pressing Escape when listbox is already closed cancels the picker and returns focus.
    await act(async () => {
      pressKey(combobox, 'Escape')
    })
    expect(host.querySelector('.placement-picker')).toBeNull()
    expect(document.activeElement).toBe(putBtn)
  })

  it('marks other cached work curation reads stale on mutation without sending a duplicate GET for the current work', async () => {
    const workA = (pickedSha: string | null) =>
      baseCuration({
        slug: 'frieren-v01',
        title: 'Frieren v01',
        volume: 1,
        editions: [
          {
            key: 'en',
            label: 'English',
            is_chapter_edition: false,
            matched: null,
            set: null,
            automatic: null,
            copies: [
              makeCopy({
                sha256: SHA_A,
                path: '/srv/manga/Frieren/v01-a.cbz',
                shown: pickedSha !== SHA_B,
                picked: pickedSha === SHA_A,
              }),
              makeCopy({
                sha256: SHA_B,
                path: '/srv/manga/Frieren/v01-b.cbz',
                shown: pickedSha === SHA_B,
                picked: pickedSha === SHA_B,
              }),
            ],
          },
        ],
      })
    const workB = (volume: number, pickedSha: string | null = null) =>
      baseCuration({
        slug: 'frieren-v02',
        title: `Frieren v02 (${volume})`,
        volume,
        editions: [
          {
            key: 'en',
            label: 'English',
            is_chapter_edition: false,
            matched: null,
            set: null,
            automatic: null,
            copies: [
              makeCopy({
                sha256: SHA_C,
                path: '/srv/manga/Frieren/v02-a.cbz',
                shown: pickedSha !== SHA_D,
                picked: pickedSha === SHA_C,
              }),
              makeCopy({
                sha256: SHA_D,
                path: '/srv/manga/Frieren/v02-b.cbz',
                shown: pickedSha === SHA_D,
                picked: pickedSha === SHA_D,
              }),
            ],
          },
        ],
      })

    let pickedA: string | null = null
    let versionB = 2
    const delayedPickB = deferred<Response>()
    const requests: { method: string; url: string }[] = []
    vi.stubGlobal(
      'fetch',
      vi.fn((input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input)
        const method = init?.method ?? 'GET'
        requests.push({ method, url })
        if (url === `/api/library/copies/${SHA_B}/pick` && method === 'POST') {
          pickedA = SHA_B
          return Promise.resolve(jsonResponse({ derive: {} }))
        }
        if (url === `/api/library/copies/${SHA_D}/pick` && method === 'POST') {
          return delayedPickB.promise
        }
        if (url === '/api/library/works/frieren-v01/curation') {
          return Promise.resolve(jsonResponse(workA(pickedA)))
        }
        if (url === '/api/library/works/frieren-v02/curation') {
          return Promise.resolve(jsonResponse(workB(versionB)))
        }
        return Promise.resolve(new Response(null, { status: 404 }))
      }),
    )

    // Pre-cache work B as fresh (not drawn).
    const readA = workCurationRead('frieren-v01')
    const readB = workCurationRead('frieren-v02')
    writeRead(readB, workB(2))
    expect(entryOf(readB)?.stale).toBe(false)

    const initialSeed = seedFor(workA(null))
    seedReads(initialSeed.reads, initialSeed.list)
    const host = mount(
      <MemoryRouter initialEntries={['/works/frieren-v01']}>
        <DocumentReads value={initialSeed.reads}>
          <nav>
            <Link to="/works/frieren-v01" data-testid="go-a">
              Go A
            </Link>
            <Link to="/works/frieren-v02" data-testid="go-b">
              Go B
            </Link>
          </nav>
          <Routes>
            <Route path="/works/:slug" element={<WorkCuration />} />
          </Routes>
        </DocumentReads>
      </MemoryRouter>,
    )

    // Mutate work A: must fetch work A exactly once (no duplicate GET) and mark work B stale without fetching it.
    versionB = 20
    await flush(() =>
      need<HTMLInputElement>(
        host,
        `input[data-choice="copies:en:${SHA_B}"]`,
      ).click(),
    )
    await land()
    expect(
      requests.filter(
        (r) =>
          r.method === 'GET' &&
          r.url === '/api/library/works/frieren-v01/curation',
      ),
    ).toHaveLength(1)
    expect(
      requests.filter(
        (r) =>
          r.method === 'GET' &&
          r.url === '/api/library/works/frieren-v02/curation',
      ),
    ).toHaveLength(0)
    expect(entryOf(readA)?.stale).toBe(false)
    expect(entryOf(readB)?.stale).toBe(true)

    // Navigating to work B sees the stale mark and fetches fresh data.
    await flush(() =>
      need<HTMLAnchorElement>(host, 'a[data-testid="go-b"]').click(),
    )
    await land()
    expect(
      requests.filter(
        (r) =>
          r.method === 'GET' &&
          r.url === '/api/library/works/frieren-v02/curation',
      ),
    ).toHaveLength(1)
    expect(host.querySelector('h1')?.textContent).toBe('Volume 20')

    // Navigating away while a mutation on work B is in flight invalidates both work B (stale, no GET) and newly drawn work A (refreshed).
    const aGetsBefore = requests.filter(
      (r) =>
        r.method === 'GET' &&
        r.url === '/api/library/works/frieren-v01/curation',
    ).length
    const bGetsBefore = requests.filter(
      (r) =>
        r.method === 'GET' &&
        r.url === '/api/library/works/frieren-v02/curation',
    ).length
    await flush(() =>
      need<HTMLInputElement>(
        host,
        `input[data-choice="copies:en:${SHA_D}"]`,
      ).click(),
    )
    await flush(() =>
      need<HTMLAnchorElement>(host, 'a[data-testid="go-a"]').click(),
    )
    await flush(() => delayedPickB.resolve(jsonResponse({ derive: {} })))
    await land()
    expect(entryOf(readB)?.stale).toBe(true)
    expect(
      requests.filter(
        (r) =>
          r.method === 'GET' &&
          r.url === '/api/library/works/frieren-v02/curation',
      ),
    ).toHaveLength(bGetsBefore)
    expect(
      requests.filter(
        (r) =>
          r.method === 'GET' &&
          r.url === '/api/library/works/frieren-v01/curation',
      ).length,
    ).toBeGreaterThan(aGetsBefore)
  })

  it('retires cleanly on 404 refresh after Kept apart Undo (chapter split, volume split, and fallback without destination)', async () => {
    // 1. Non-volume-side chapter split Undo on a chapter entry -> 404 links to rejoined volume.
    const entryData = baseCuration({
      slug: 'frieren-chapters',
      title: 'Frieren',
      volume: null,
      chapter_entry: true,
      series: { id: 3, title: 'Frieren' },
      kept_apart: [
        {
          kind: 'chapter',
          id: 81,
          split: 1,
          chapter_sha256: SHA_A,
          chapter_path: '/srv/raw/ch001.cbz',
          series: 'Frieren',
          volume: 1,
          slug: 'frieren-v01',
          is_volume_side: false,
        },
      ],
    })
    vi.stubGlobal(
      'fetch',
      vi.fn((input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input)
        if (
          url === '/api/library/chapter-matches/81/split' &&
          init?.method === 'DELETE'
        ) {
          return Promise.resolve(jsonResponse({ derive: {} }))
        }
        if (url === '/api/library/works/frieren-chapters/curation') {
          return Promise.resolve(new Response('not found', { status: 404 }))
        }
        return Promise.resolve(new Response(null, { status: 404 }))
      }),
    )

    const entryHost = mountWork('/works/frieren-chapters', seedFor(entryData))
    await flush(() =>
      need<HTMLButtonElement>(
        entryHost,
        'button[name="undo-chapter-split"]',
      ).click(),
    )
    await land()

    expect(entryHost.querySelector('[role="alert"]')).toBeNull()
    expect(entryHost.querySelector('.kept-apart-list')).toBeNull()
    const entryRetired = need(entryHost, '.work-curation-retired')
    expect(document.activeElement).toBe(entryRetired)
    expect(
      need<HTMLAnchorElement>(entryRetired, 'a[href="/works/frieren-v01"]')
        .textContent,
    ).toBe('Frieren v01')
    expect(
      need<HTMLAnchorElement>(entryRetired, 'a[href="/series/3"]').textContent,
    ).toBe('Back to Frieren')
    unmount(entryHost)

    // 2. Volume split Undo -> 404 links to rejoined volume.
    const volumeData = baseCuration({
      slug: 'frieren-v01-alt',
      title: 'Frieren v01',
      volume: 1,
      chapter_entry: false,
      series: { id: 3, title: 'Frieren' },
      kept_apart: [
        {
          kind: 'volume',
          id: 82,
          split: 2,
          series: 'Frieren',
          volume: 1,
          slug: 'frieren-v01',
        },
      ],
    })
    vi.stubGlobal(
      'fetch',
      vi.fn((input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input)
        if (
          url === '/api/library/matches/82/split' &&
          init?.method === 'DELETE'
        ) {
          return Promise.resolve(jsonResponse({ derive: {} }))
        }
        if (url === '/api/library/works/frieren-v01-alt/curation') {
          return Promise.resolve(new Response('not found', { status: 404 }))
        }
        return Promise.resolve(new Response(null, { status: 404 }))
      }),
    )

    const volHost = mountWork('/works/frieren-v01-alt', seedFor(volumeData))
    await flush(() =>
      need<HTMLButtonElement>(volHost, 'button[name="undo-split"]').click(),
    )
    await land()

    expect(volHost.querySelector('[role="alert"]')).toBeNull()
    expect(volHost.querySelector('.kept-apart-list')).toBeNull()
    const volRetired = need(volHost, '.work-curation-retired')
    expect(volRetired.textContent).toContain('No files remain in this work')
    expect(
      need<HTMLAnchorElement>(volRetired, 'a[href="/works/frieren-v01"]')
        .textContent,
    ).toBe('Frieren v01')
    expect(
      need<HTMLAnchorElement>(volRetired, 'a[href="/series/3"]').textContent,
    ).toBe('Back to Frieren')
    unmount(volHost)

    // 3. 404 retirement without a destination slug or series links back to `/`.
    const standaloneData = baseCuration({
      slug: 'orphan-v01',
      title: 'Orphan v01',
      volume: null,
      chapter_entry: false,
      series: null,
      editions: [
        {
          key: 'raw',
          label: 'Raw',
          is_chapter_edition: true,
          matched: null,
          set: null,
          automatic: null,
          chapters: [
            makeChapter({
              sha256: SHA_A,
              path: '/srv/raw/ch001.cbz',
              chapter_label: 'Chapter 1',
              placement: { kind: 'hand', series: 'orphan', volume: 1 },
              can_undo_hand: true,
              hand_sha256: SHA_A,
            }),
          ],
        },
      ],
    })
    vi.stubGlobal(
      'fetch',
      vi.fn((input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input)
        if (
          url === `/api/library/chapters/${SHA_A}/placement` &&
          init?.method === 'DELETE'
        ) {
          return Promise.resolve(jsonResponse({ derive: {} }))
        }
        if (url === '/api/library/works/orphan-v01/curation') {
          return Promise.resolve(new Response('not found', { status: 404 }))
        }
        return Promise.resolve(new Response(null, { status: 404 }))
      }),
    )

    const standaloneHost = mountWork(
      '/works/orphan-v01',
      seedFor(standaloneData),
    )
    await flush(() =>
      need<HTMLButtonElement>(
        standaloneHost,
        'button[name="undo-hand"]',
      ).click(),
    )
    await land()

    expect(standaloneHost.querySelector('[role="alert"]')).toBeNull()
    expect(standaloneHost.querySelector('.chapter-list')).toBeNull()
    const standaloneRetired = need(standaloneHost, '.work-curation-retired')
    expect(
      need<HTMLAnchorElement>(standaloneRetired, 'a[href="/"]').textContent,
    ).toBe('Back to library')
  })
})

describe('CopyPageInspector standalone edge cases', () => {
  it('supports initialPage clamping, Previous page button, Shift+Tab wrap, 0-page empty copy, equal label/path, prop change reset, and activeElement fallback focus', async () => {
    const trigger = document.createElement('button')
    document.body.append(trigger)
    trigger.focus()

    const onClose = vi.fn()
    const firstCopy = {
      sha256: SHA_A,
      label: '/srv/same-label.cbz',
      path: '/srv/same-label.cbz',
      pages: 4,
      initialPage: 99,
    }
    const host = mount(<CopyPageInspector copy={firstCopy} onClose={onClose} />)
    const dialog = need(host, '[role="dialog"]')
    // label === path omits duplicate .copy-inspector-path; initialPage=99 clamps to Page 4 of 4.
    expect(dialog.querySelector('.copy-inspector-path')).toBeNull()
    expect(dialog.querySelector('.copy-inspector-counter')?.textContent).toBe(
      'Page 4 of 4',
    )

    // ArrowRight at last page stays clamped; Previous page button steps backward; ArrowLeft at page 0 stays clamped.
    await act(async () => {
      document.dispatchEvent(
        new KeyboardEvent('keydown', { key: 'ArrowRight', bubbles: true }),
      )
    })
    expect(dialog.querySelector('.copy-inspector-counter')?.textContent).toBe(
      'Page 4 of 4',
    )
    await flush(() =>
      need<HTMLButtonElement>(
        dialog,
        'button[aria-label="Previous page"]',
      ).click(),
    )
    expect(dialog.querySelector('.copy-inspector-counter')?.textContent).toBe(
      'Page 3 of 4',
    )
    await flush(() =>
      need<HTMLButtonElement>(
        dialog,
        '.copy-inspector-thumb[aria-label="Page 1"]',
      ).click(),
    )
    await act(async () => {
      document.dispatchEvent(
        new KeyboardEvent('keydown', { key: 'ArrowLeft', bubbles: true }),
      )
    })
    expect(dialog.querySelector('.copy-inspector-counter')?.textContent).toBe(
      'Page 1 of 4',
    )
    await act(async () => {
      document.dispatchEvent(
        new KeyboardEvent('keydown', { key: 'ArrowRight', bubbles: true }),
      )
    })
    expect(dialog.querySelector('.copy-inspector-counter')?.textContent).toBe(
      'Page 2 of 4',
    )

    // Shift+Tab from Close button wraps to last filmstrip thumb; Ctrl+Tab and middle Tab are left alone.
    const closeBtn = need<HTMLButtonElement>(
      dialog,
      'button[aria-label="Close"]',
    )
    const thumbs = dialog.querySelectorAll<HTMLButtonElement>(
      '.copy-inspector-thumb',
    )
    act(() => closeBtn.focus())
    const ctrlTab = new KeyboardEvent('keydown', {
      key: 'Tab',
      ctrlKey: true,
      bubbles: true,
      cancelable: true,
    })
    const midTab = new KeyboardEvent('keydown', {
      key: 'Tab',
      bubbles: true,
      cancelable: true,
    })
    const shiftTab = new KeyboardEvent('keydown', {
      key: 'Tab',
      shiftKey: true,
      bubbles: true,
      cancelable: true,
    })
    await act(async () => {
      document.dispatchEvent(ctrlTab)
      document.dispatchEvent(midTab)
      document.dispatchEvent(shiftTab)
    })
    expect(ctrlTab.defaultPrevented).toBe(false)
    expect(midTab.defaultPrevented).toBe(false)
    expect(shiftTab.defaultPrevented).toBe(true)
    expect(document.activeElement).toBe(thumbs[thumbs.length - 1])

    // Shift+Tab when dialog container itself has focus wraps to last tabbable.
    act(() => dialog.focus())
    await act(async () => {
      document.dispatchEvent(
        new KeyboardEvent('keydown', {
          key: 'Tab',
          shiftKey: true,
          bubbles: true,
          cancelable: true,
        }),
      )
    })
    expect(document.activeElement).toBe(thumbs[thumbs.length - 1])

    // Rerendering with a different copy resets page & error cleanly; 0-page copy shows empty message.
    await flush(() =>
      need<HTMLImageElement>(dialog, 'img.copy-inspector-image').dispatchEvent(
        new Event('error'),
      ),
    )
    expect(dialog.querySelector('.copy-inspector-error')).not.toBeNull()
    rerender(
      <CopyPageInspector
        copy={{
          sha256: SHA_B,
          label: 'Empty Copy',
          path: '/srv/empty.cbz',
          pages: 0,
        }}
        onClose={onClose}
      />,
    )
    expect(dialog.querySelector('.copy-inspector-error')).toBeNull()
    expect(dialog.querySelector('.copy-inspector-counter')?.textContent).toBe(
      '0 pages',
    )
    expect(dialog.querySelector('.copy-inspector-empty')?.textContent).toBe(
      'No pages in this copy.',
    )
    await act(async () => {
      document.dispatchEvent(
        new KeyboardEvent('keydown', { key: 'ArrowRight', bubbles: true }),
      )
    })
    expect(dialog.querySelector('.copy-inspector-counter')?.textContent).toBe(
      '0 pages',
    )

    // Unmounting returns focus to prior activeElement when returnFocusTo was omitted.
    rerender(<div />)
    expect(document.activeElement).toBe(trigger)
    trigger.remove()
  })

  it('ignores modified ArrowLeft/ArrowRight shortcuts and recaptures Tab/Shift+Tab when focus is outside the dialog', async () => {
    const outsideBtn = document.createElement('button')
    outsideBtn.type = 'button'
    outsideBtn.textContent = 'Outside'
    document.body.append(outsideBtn)

    const onClose = vi.fn()
    const host = mount(
      <CopyPageInspector
        copy={{
          sha256: SHA_A,
          label: 'Chapter 1',
          path: '/srv/ch001.cbz',
          pages: 4,
          initialPage: 1,
        }}
        onClose={onClose}
      />,
    )
    const dialog = need(host, '[role="dialog"]')
    expect(dialog.querySelector('.copy-inspector-counter')?.textContent).toBe(
      'Page 2 of 4',
    )

    const modifiedArrows = [
      new KeyboardEvent('keydown', {
        key: 'ArrowLeft',
        altKey: true,
        bubbles: true,
        cancelable: true,
      }),
      new KeyboardEvent('keydown', {
        key: 'ArrowLeft',
        metaKey: true,
        bubbles: true,
        cancelable: true,
      }),
      new KeyboardEvent('keydown', {
        key: 'ArrowLeft',
        ctrlKey: true,
        bubbles: true,
        cancelable: true,
      }),
      new KeyboardEvent('keydown', {
        key: 'ArrowLeft',
        shiftKey: true,
        bubbles: true,
        cancelable: true,
      }),
      new KeyboardEvent('keydown', {
        key: 'ArrowRight',
        ctrlKey: true,
        bubbles: true,
        cancelable: true,
      }),
      new KeyboardEvent('keydown', {
        key: 'ArrowRight',
        altKey: true,
        bubbles: true,
        cancelable: true,
      }),
      new KeyboardEvent('keydown', {
        key: 'ArrowRight',
        metaKey: true,
        bubbles: true,
        cancelable: true,
      }),
      new KeyboardEvent('keydown', {
        key: 'ArrowRight',
        shiftKey: true,
        bubbles: true,
        cancelable: true,
      }),
    ]
    await act(async () => {
      for (const ev of modifiedArrows) document.dispatchEvent(ev)
    })
    for (const ev of modifiedArrows) {
      expect(ev.defaultPrevented).toBe(false)
    }
    expect(dialog.querySelector('.copy-inspector-counter')?.textContent).toBe(
      'Page 2 of 4',
    )

    const closeBtn = need<HTMLButtonElement>(
      dialog,
      'button[aria-label="Close"]',
    )
    const thumbs = dialog.querySelectorAll<HTMLButtonElement>(
      '.copy-inspector-thumb',
    )
    const lastThumb = thumbs[thumbs.length - 1]

    // Focus outside the dialog: Tab recaptures to first tabbable; Shift+Tab recaptures to last.
    act(() => outsideBtn.focus())
    expect(document.activeElement).toBe(outsideBtn)
    const tabFromOutside = new KeyboardEvent('keydown', {
      key: 'Tab',
      bubbles: true,
      cancelable: true,
    })
    await act(async () => {
      document.dispatchEvent(tabFromOutside)
    })
    expect(tabFromOutside.defaultPrevented).toBe(true)
    expect(document.activeElement).toBe(closeBtn)

    act(() => outsideBtn.focus())
    expect(document.activeElement).toBe(outsideBtn)
    const shiftTabFromOutside = new KeyboardEvent('keydown', {
      key: 'Tab',
      shiftKey: true,
      bubbles: true,
      cancelable: true,
    })
    await act(async () => {
      document.dispatchEvent(shiftTabFromOutside)
    })
    expect(shiftTabFromOutside.defaultPrevented).toBe(true)
    expect(document.activeElement).toBe(lastThumb)

    unmount(host)
    outsideBtn.remove()
  })

  it('keeps focus undisturbed when totalPages updates while open and updates ArrowRight bounds', async () => {
    const triggerBtn = document.createElement('button')
    triggerBtn.type = 'button'
    triggerBtn.textContent = 'Open'
    document.body.append(triggerBtn)
    triggerBtn.focus()

    const onClose = vi.fn()
    const baseCopy = {
      sha256: SHA_A,
      label: 'Chapter 1',
      path: '/srv/ch001.cbz',
      pages: 4,
      initialPage: 3,
      returnFocusTo: triggerBtn,
    }
    const host = mount(<CopyPageInspector copy={baseCopy} onClose={onClose} />)
    const dialog = need(host, '[role="dialog"]')
    const closeBtn = need<HTMLButtonElement>(
      dialog,
      'button[aria-label="Close"]',
    )
    act(() => closeBtn.focus())
    expect(document.activeElement).toBe(closeBtn)

    const triggerFocusSpy = vi.spyOn(triggerBtn, 'focus')
    const dialogFocusSpy = vi.spyOn(dialog, 'focus')

    rerender(
      <CopyPageInspector copy={{ ...baseCopy, pages: 6 }} onClose={onClose} />,
    )

    expect(triggerFocusSpy).not.toHaveBeenCalled()
    expect(dialogFocusSpy).not.toHaveBeenCalled()
    expect(document.activeElement).toBe(closeBtn)

    // ArrowRight uses the updated totalPages bound (page 4 -> 5 of 6).
    await act(async () => {
      document.dispatchEvent(
        new KeyboardEvent('keydown', {
          key: 'ArrowRight',
          bubbles: true,
          cancelable: true,
        }),
      )
    })
    expect(dialog.querySelector('.copy-inspector-counter')?.textContent).toBe(
      'Page 5 of 6',
    )

    unmount(host)
    expect(triggerFocusSpy).toHaveBeenCalledTimes(1)
    triggerBtn.remove()
  })
})
