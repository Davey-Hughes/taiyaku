import { afterEach, expect, it, vi } from 'vitest'
import { putProgress } from '../src/api'
import { CoverToggle, SelectRow } from '../src/CoverSelect'
import * as pageReads from '../src/pageReads'
import { useCoverSelection } from '../src/useCoverSelection'
import { deferred, flush } from './support/async'
import { press } from './support/input'
import { mount } from './support/mount'

function drawSelection() {
  function Page() {
    const selection = useCoverSelection('library', { library: 3 })
    return (
      <>
        <SelectRow selection={selection} />
        <CoverToggle
          selection={selection}
          list="grid"
          order={['book:1']}
          cover="book:1"
          title="One"
        />
      </>
    )
  }
  return mount(<Page />)
}

function button(host: ParentNode, name: string): HTMLButtonElement {
  const found = [...host.querySelectorAll('button')].find(
    (node) => (node.getAttribute('aria-label') ?? node.textContent) === name,
  )
  if (!found) throw new Error(`no ${name} button`)
  return found
}

afterEach(() => {
  vi.restoreAllMocks()
  vi.unstubAllGlobals()
})

it('one submit survives a slow response', async () => {
  const response = deferred<Response>()
  const fetch = vi
    .fn<typeof globalThis.fetch>()
    .mockReturnValueOnce(response.promise)
    .mockResolvedValueOnce(new Response(null, { status: 204 }))
  vi.stubGlobal('fetch', fetch)
  const refresh = vi
    .spyOn(pageReads, 'invalidateLibraryViews')
    .mockRejectedValue(new Error('refresh failed'))
  const host = drawSelection()
  const entry = button(host, 'Select')
  entry.focus()
  await press(entry)
  expect(button(host, 'Select')).toBe(entry)
  expect(entry.getAttribute('aria-pressed')).toBe('true')
  expect(document.activeElement).toBe(entry)
  expect(button(host, 'Mark as read').disabled).toBe(true)
  expect(button(host, 'Mark as unread').disabled).toBe(true)
  await press(button(host, 'One'))
  const read = button(host, 'Mark as read')
  await flush(() => {
    read.click()
    read.click()
  })
  expect(read.disabled).toBe(true)
  expect(button(host, 'One').getAttribute('aria-pressed')).toBe('true')
  expect(fetch).toHaveBeenCalledTimes(1)
  expect(refresh).not.toHaveBeenCalled()

  await flush(() =>
    response.resolve(
      new Response(
        'The selection has changed or is unavailable. Refresh and try again.',
        { status: 409 },
      ),
    ),
  )
  expect(host.querySelector('.select-row [role="alert"]')?.textContent).toBe(
    'The selection has changed or is unavailable. Refresh and try again.',
  )
  expect(button(host, 'One').getAttribute('aria-pressed')).toBe('true')
  expect(read.disabled).toBe(false)
  await press(read)

  expect(fetch).toHaveBeenCalledTimes(2)
  expect(JSON.parse(fetch.mock.calls[1][1]?.body as string)).toEqual({
    action: 'read',
    works: [1],
    series: [],
  })
  expect(refresh).toHaveBeenCalledTimes(1)
  expect(document.activeElement).toBe(button(host, 'Select'))
  expect(
    [...host.querySelectorAll('button')].map((b) => b.textContent),
  ).not.toContain('Mark as read')
})

it('waits for a reader progress PUT before posting a mark', async () => {
  const save = deferred<Response>()
  const fetch = vi
    .fn<typeof globalThis.fetch>()
    .mockReturnValueOnce(save.promise)
    .mockResolvedValueOnce(new Response(null, { status: 204 }))
  vi.stubGlobal('fetch', fetch)
  const host = drawSelection()
  await press(button(host, 'Select'))
  await press(button(host, 'One'))
  const out = putProgress('one', { edition: 'raw', slot: 3 })
  await press(button(host, 'Mark as unread'))
  expect(fetch.mock.calls.map(([, init]) => init?.method)).toEqual(['PUT'])
  await flush(() => save.resolve(new Response(null, { status: 204 })))
  await out
  expect(fetch.mock.calls.map(([url, init]) => [url, init?.method])).toEqual([
    ['/api/works/one/progress', 'PUT'],
    ['/api/library/marks?library=3', 'POST'],
  ])
})

it('restores Select after Escape from a focused cover', async () => {
  const host = drawSelection()
  await press(button(host, 'Select One'))
  const cover = button(host, 'One')
  await flush(() => {
    cover.focus()
    cover.dispatchEvent(
      new KeyboardEvent('keydown', {
        key: 'Escape',
        bubbles: true,
        cancelable: true,
      }),
    )
  })
  expect(button(host, 'Select').getAttribute('aria-pressed')).toBe('false')
  expect(host.querySelector('.cover-toggle')).toBeNull()
  expect(document.activeElement).toBe(button(host, 'Select'))
})

it('does not let a cancelled request clear a new selection on the same page', async () => {
  const response = deferred<Response>()
  vi.stubGlobal('fetch', vi.fn().mockReturnValue(response.promise))
  const host = drawSelection()
  await press(button(host, 'Select One'))
  await press(button(host, 'Mark as read'))
  await press(button(host, 'Select'))
  await press(button(host, 'Select One'))
  await flush(() => response.resolve(new Response(null, { status: 204 })))
  expect(button(host, 'One').getAttribute('aria-pressed')).toBe('true')
})

it('shows the thrown message for a plain network error', async () => {
  vi.stubGlobal(
    'fetch',
    vi.fn().mockRejectedValue(new Error('network offline')),
  )
  const host = drawSelection()
  await press(button(host, 'Select One'))
  await press(button(host, 'Mark as read'))
  expect(host.querySelector('.select-row [role="alert"]')?.textContent).toBe(
    'network offline',
  )
})
