import { beforeEach, describe, expect, it, vi } from 'vitest'
import { progressSavedWithin } from '../src/api'
import * as library from '../src/library'
import { invalidateLibraryViews } from '../src/pageReads'
import { VolumeMarks } from '../src/VolumeMarks.tsx'
import { deferred, flush } from './support/async'
import { press } from './support/input'
import { mount, rerender } from './support/mount'

vi.mock('../src/api', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/api')>()),
  progressSavedWithin: vi.fn(() => Promise.resolve()),
}))

vi.mock('../src/library', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/library')>()),
  markCovers: vi.fn(() => Promise.resolve()),
}))

vi.mock('../src/pageReads', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/pageReads')>()),
  invalidateLibraryViews: vi.fn(() => Promise.resolve()),
}))

const work = (over: Partial<library.WorkCard> = {}): library.WorkCard => ({
  id: 1,
  slug: 'a-v01',
  title: 'A v01',
  volume: 1,
  aligned: false,
  pages: 180,
  editions: [],
  opens: 'raw',
  unread: false,
  ...over,
})

const buttons = (host: HTMLElement) => [
  ...host.querySelectorAll<HTMLButtonElement>('.volume-marks button'),
]
const labels = (host: HTMLElement) => buttons(host).map((b) => b.textContent)
const named = (host: HTMLElement, label: string) => {
  const found = buttons(host).find((b) => b.textContent === label)
  if (found === undefined) throw new Error(`no button ${label}`)
  return found
}

beforeEach(() => {
  vi.clearAllMocks()
})

describe('VolumeMarks', () => {
  it.each([
    ['unread', { unread: true }, ['Mark as read']],
    ['finished', { unread: false, finished: true }, ['Mark as unread']],
    ['part-read', { unread: false }, ['Mark as read', 'Mark as unread']],
  ])('draws only the marks that apply: %s', (_, over, expected) => {
    const host = mount(<VolumeMarks work={work(over)} />)
    expect(labels(host)).toEqual(expected)
  })

  it('marks the one volume in the page’s narrowing, once its saves are in', async () => {
    const saves = deferred<void>()
    vi.mocked(progressSavedWithin).mockReturnValueOnce(saves.promise)
    const host = mount(
      <VolumeMarks work={work({ unread: true })} narrow={{ library: 3 }} />,
    )
    await press(named(host, 'Mark as read'))
    expect(library.markCovers).not.toHaveBeenCalled()
    await flush(() => saves.resolve())
    expect(vi.mocked(library.markCovers).mock.calls).toEqual([
      ['read', new Set(['book:1']), { library: 3 }],
    ])
    expect(invalidateLibraryViews).toHaveBeenCalledTimes(1)
  })

  it('sends one request while a mark is out', async () => {
    const answer = deferred<void>()
    vi.mocked(library.markCovers).mockReturnValueOnce(answer.promise)
    const host = mount(<VolumeMarks work={work()} />)
    const read = named(host, 'Mark as read')
    await press(read)
    await press(read)
    await press(named(host, 'Mark as unread'))
    expect(library.markCovers).toHaveBeenCalledTimes(1)
    // Held by aria-disabled, which leaves the focus where it is.
    expect(buttons(host).map((b) => [b.ariaDisabled, b.disabled])).toEqual([
      ['true', false],
      ['true', false],
    ])
    await flush(() => answer.resolve())
    await flush()
    expect(buttons(host).map((b) => b.ariaDisabled)).toEqual(['false', 'false'])
  })

  it('reports no failure when only the read after a mark fails', async () => {
    vi.mocked(invalidateLibraryViews).mockRejectedValueOnce(
      new Error('the library did not answer'),
    )
    const host = mount(<VolumeMarks work={work({ unread: true })} />)
    await press(named(host, 'Mark as read'))
    await flush()
    expect(invalidateLibraryViews).toHaveBeenCalledTimes(1)
    expect(host.querySelector('[role="alert"]')).toBeNull()
    expect(named(host, 'Mark as read').ariaDisabled).toBe('false')
  })

  // A browser presses a focused button from Enter's keydown, so preventing
  // that default is what refuses the press.
  it.each([
    ['a held Enter', { key: 'Enter', repeat: true }, true],
    ['a first Enter', { key: 'Enter', repeat: false }, false],
    ['another held key', { key: 'Tab', repeat: true }, false],
  ])('refuses the press of a held Enter alone: %s', (_, init, refused) => {
    const host = mount(<VolumeMarks work={work({ unread: true })} />)
    const keydown = new KeyboardEvent('keydown', {
      ...init,
      bubbles: true,
      cancelable: true,
    })
    named(host, 'Mark as read').dispatchEvent(keydown)
    expect(keydown.defaultPrevented).toBe(refused)
  })

  it('says why a mark was refused, and takes another try', async () => {
    vi.mocked(library.markCovers).mockRejectedValueOnce(
      new Error('the library is being scanned'),
    )
    const again = deferred<void>()
    vi.mocked(library.markCovers).mockReturnValueOnce(again.promise)
    const host = mount(<VolumeMarks work={work({ unread: true })} />)
    await press(named(host, 'Mark as read'))
    await flush()
    expect(host.querySelector('[role="alert"]')?.textContent).toBe(
      'the library is being scanned',
    )
    expect(invalidateLibraryViews).not.toHaveBeenCalled()
    await press(named(host, 'Mark as read'))
    expect(library.markCovers).toHaveBeenCalledTimes(2)
    expect(host.querySelector('[role="alert"]')).toBeNull()
  })

  it.each([
    [
      { unread: false, finished: true },
      'Mark as unread',
      { unread: true },
      'Mark as read',
    ],
    [
      { unread: true },
      'Mark as read',
      { unread: false, finished: true },
      'Mark as unread',
    ],
  ])(
    'keeps focus when the pressed button goes: %o',
    async (before, pressed, after, left) => {
      const host = mount(<VolumeMarks work={work(before)} />)
      const button = named(host, pressed)
      button.focus()
      await press(button)
      rerender(<VolumeMarks work={work({ finished: false, ...after })} />)
      expect(document.activeElement).toBe(named(host, left))
    },
  )

  it('takes no focus the person has moved elsewhere', async () => {
    const host = mount(
      <>
        <input />
        <VolumeMarks work={work({ finished: true })} />
      </>,
    )
    const button = named(host, 'Mark as unread')
    button.focus()
    await press(button)
    const box = host.querySelector('input')
    box?.focus()
    rerender(
      <>
        <input />
        <VolumeMarks work={work({ unread: true })} />
      </>,
    )
    expect(document.activeElement).toBe(box)
  })
})
