import { MemoryRouter } from 'react-router'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import { AlignSuggestions } from '../src/AlignSuggestions.tsx'
import * as align from '../src/alignSuggestions'
import type { ProposalState } from '../src/curation'
import { flush } from './support/async'
import { mount, rerender } from './support/mount'

vi.mock('../src/alignSuggestions', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/alignSuggestions')>()),
  alignSuggestionDetail: vi.fn(),
  acceptAlignSuggestion: vi.fn(),
  dismissAlignSuggestion: vi.fn(),
}))

const side = (series: string, volume: number, key: string) => ({
  sha256: `${key}${volume}`.padEnd(64, '0'),
  slug: `${key}-v${volume}`,
  series,
  volume,
  volume_end: null,
  key,
  kind: null,
  path: `/srv/manga/${series}/v${volume}.cbz`,
  pages: 200,
  slots: 200,
})

const suggestion = (id: number): align.AlignSuggestion => ({
  id,
  v: 0.7,
  long_paired: 140,
  a: side('Kaguya-sama', id, 'ja'),
  b: side('Love Is War', id, 'en'),
  decided_at: null,
  in_effect: false,
})

const detail = (id: number, open = true): align.AlignDetail => {
  const s = suggestion(id)
  return {
    suggestion: s,
    pages: [[0, 0]],
    preview: open
      ? {
          moves: [
            {
              path: s.b.path,
              before: { series: s.b.series, work: s.b.slug, edition: 'en' },
              after: { series: s.a.series, work: s.a.slug, edition: 'en' },
            },
          ],
          reason: null,
        }
      : null,
  }
}

const onChanged = vi.fn()

const list = (ids: number[], state: ProposalState = 'open') => (
  <MemoryRouter>
    <AlignSuggestions
      suggestions={ids.map(suggestion)}
      state={state}
      libraryRevision={0}
      onChanged={onChanged}
    />
  </MemoryRouter>
)

/** The control `selector` names in the `at`th row, focused as a press would. */
function focusedIn(host: HTMLElement, at: number, selector: string) {
  const row = host.querySelectorAll('.proposal-list > li')[at]
  const button = row?.querySelector<HTMLButtonElement>(selector)
  if (button == null) throw new Error(`no ${selector} in row ${at}`)
  button.focus()
  return button
}

const press = (host: HTMLElement, at: number, selector: string) =>
  flush(() => focusedIn(host, at, selector).click())

/** The row holding the focus, by its pair's volume; `undefined` for none. */
const focusedRow = () =>
  document.activeElement?.classList.contains('align-line')
    ? document.activeElement.querySelector('.align-tag')?.textContent
    : undefined

const refuse = (status: number, body: string) =>
  new Error(`/api/library/matches/2/dismiss: ${status} ${body}`)

beforeEach(() => {
  onChanged.mockReset()
  vi.mocked(align.alignSuggestionDetail)
    .mockReset()
    .mockImplementation(async (id) => detail(id))
  vi.mocked(align.acceptAlignSuggestion)
    .mockReset()
    .mockResolvedValue({ sequence: 1 })
  vi.mocked(align.dismissAlignSuggestion).mockReset().mockResolvedValue()
})

describe('AlignSuggestions: where the focus goes once a row is decided', () => {
  it.each([
    ['the next row', [1, 2, 3], 1, [1, 3], 'v03 · ja'],
    ['the new last row, after the last', [1, 2, 3], 2, [1, 2], 'v02 · ja'],
    ['the next row still listed', [1, 2, 3, 4], 0, [3, 4], 'v03 · ja'],
  ])('is %s after a dismissal', async (_, before, at, after, found) => {
    const host = mount(list(before))
    await press(host, at, '.dismiss')
    expect(onChanged).toHaveBeenCalledTimes(1)
    rerender(list(after))
    expect(focusedRow()).toBe(found)
  })

  it('is the next row after an accept, which asks for the list again', async () => {
    const host = mount(list([1, 2]))
    await press(host, 0, '.align-line')
    await press(host, 0, 'button.accept')
    expect(align.acceptAlignSuggestion).toHaveBeenCalledWith(1)
    expect(onChanged).toHaveBeenCalledTimes(1)
    rerender(list([2]))
    expect(focusedRow()).toBe('v02 · ja')
  })

  it('is the empty state once none is left', async () => {
    const host = mount(list([1]))
    await press(host, 0, '.dismiss')
    rerender(list([]))
    expect(document.activeElement).not.toBe(document.body)
    expect(document.activeElement?.textContent).toMatch(/^Nothing to align/)
  })

  it('stays where the person has put it since', async () => {
    const host = mount(list([1, 2, 3]))
    await press(host, 0, '.dismiss')
    const moved = focusedIn(host, 2, '.align-line')
    rerender(list([2, 3]))
    expect(document.activeElement).toBe(moved)
  })

  it('is left alone when a row goes that nobody here decided', async () => {
    mount(list([1, 2]))
    rerender(list([2]))
    expect(document.activeElement).toBe(document.body)
  })

  it('is not moved later by a write whose row stayed', async () => {
    const host = mount(list([1, 2]))
    vi.mocked(align.dismissAlignSuggestion).mockRejectedValueOnce(
      refuse(409, 'a scan is running'),
    )
    await press(host, 0, '.dismiss')
    rerender(list([1, 2]))
    focusedIn(host, 0, '.dismiss').blur()
    rerender(list([2]))
    expect(document.activeElement).toBe(document.body)
  })
})

describe('AlignSuggestions: the row that is open', () => {
  const open = (host: HTMLElement) =>
    [...host.querySelectorAll('.align-line')].map((line) =>
      line.getAttribute('aria-expanded'),
    )

  it('is one at a time, and closes when its pair leaves the list', async () => {
    const host = mount(list([1, 2]))
    await press(host, 0, '.align-line')
    await press(host, 1, '.align-line')
    expect(open(host)).toEqual(['false', 'true'])

    rerender(list([1]))
    expect(open(host)).toEqual(['false'])
    // Back, as an undone accept brings it: it was closed, not hidden.
    rerender(list([1, 2]))
    expect(open(host)).toEqual(['false', 'false'])
  })
})

describe('AlignSuggestions: rows refused for one directory', () => {
  it('tells an open row how many others are refused beside it', async () => {
    const DIR = '/srv/manga/Love Is War'
    const refusedRow = (id: number, blocked_in = DIR) => ({
      ...suggestion(id),
      cannot_apply: 'key-taken' as const,
      blocked_in,
    })
    const file = (id: number) => ({
      ...suggestion(id).b,
      path: `${DIR}/v${id}.cbz`,
      root_id: 3,
    })
    vi.mocked(align.alignSuggestionDetail).mockResolvedValue({
      ...detail(1),
      preview: {
        moves: [],
        reason: 'the join would put two files under one edition key',
        blocked_by: {
          kind: 'key-taken',
          key: 'en',
          holder: file(9),
          moving: file(1),
          pattern: 'Love Is War/',
          suggested_key: 'en-love-is-war',
          ends_split: null,
          set_series: 'Kaguya-sama',
          no_series: null,
        },
      },
    })
    const host = mount(
      <MemoryRouter>
        <AlignSuggestions
          suggestions={[
            refusedRow(1),
            refusedRow(2),
            refusedRow(3),
            refusedRow(4, '/srv/manga/Other'),
          ]}
          state="open"
          libraryRevision={0}
          onChanged={onChanged}
        />
      </MemoryRouter>,
    )
    await press(host, 0, '.align-line')
    expect(host.querySelector('.same-directory')?.textContent).toMatch(
      /^2 other open rows /,
    )
  })
})

describe('AlignSuggestions: a pair another administrator decided', () => {
  const ALREADY = 'pair 2 is already dismissed'

  it.each(['.dismiss', 'button.accept'])(
    'asks for the list again when %s is refused, and keeps the words once the row goes',
    async (control) => {
      vi.mocked(align.dismissAlignSuggestion).mockRejectedValue(
        refuse(409, ALREADY),
      )
      vi.mocked(align.acceptAlignSuggestion).mockRejectedValue(
        refuse(409, ALREADY),
      )
      const host = mount(list([1, 2, 3]))
      await press(host, 1, '.align-line')
      await press(host, 1, control)
      expect(onChanged).toHaveBeenCalledTimes(1)
      const words = () =>
        [...host.querySelectorAll('[role="alert"]')].map((p) => p.textContent)
      expect(words(), 'in the row while it is drawn').toEqual([ALREADY])

      rerender(list([1, 3]))
      expect(words()).toEqual([`Kaguya-sama v02 ⇄ Love Is War v02: ${ALREADY}`])
      expect(focusedRow()).toBe('v03 · ja')

      rerender(list([1], 'dismissed'))
      expect(words(), 'not over another state').toEqual([])
    },
  )

  it('does not ask again for a failure that says nothing of the list', async () => {
    vi.mocked(align.dismissAlignSuggestion).mockRejectedValue(
      refuse(500, 'the store refused a write'),
    )
    const host = mount(list([1, 2]))
    await press(host, 1, '.dismiss')
    expect(onChanged).not.toHaveBeenCalled()
    expect(host.querySelector('.write-failure')).not.toBeNull()
  })

  it('says so in a row opened after it was decided, and offers the list again', async () => {
    vi.mocked(align.alignSuggestionDetail).mockResolvedValue(detail(1, false))
    const host = mount(list([1, 2]))
    await press(host, 0, '.align-line')
    expect(host.querySelector('.align-unread p')?.textContent).toBe(
      'This suggestion has changed since this list was read, so there is nothing to answer here.',
    )
    expect(host.querySelector('button.accept')).toBeNull()
    await press(host, 0, '.align-unread button')
    expect(onChanged).toHaveBeenCalledTimes(1)
  })

  it('says nothing of the kind in a decided list, whose rows have no preview', async () => {
    vi.mocked(align.alignSuggestionDetail).mockResolvedValue(detail(1, false))
    const host = mount(list([1], 'accepted'))
    await press(host, 0, '.align-line')
    expect(host.querySelector('.page-pairs')).not.toBeNull()
    expect(host.querySelector('.align-unread')).toBeNull()
  })
})
