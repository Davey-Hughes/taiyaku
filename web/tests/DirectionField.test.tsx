import { Activity, act } from 'react'
import { MemoryRouter } from 'react-router'
import { afterEach, describe, expect, it, vi } from 'vitest'
import { BrowseControlsContext } from '../src/browseModule'
import { DirectionField } from '../src/DirectionField'
import type { Direction } from '../src/modules/direction'
import {
  type DirectionEntry,
  type DirectionTarget,
  forgetDirectionSaves,
  saveDirection,
  unsavedDirection,
} from '../src/readingDirection'
import { ViewMenu } from '../src/ViewMenu'
import { deferred } from './support/async'
import { mount, rerender } from './support/mount'

const SERIES: DirectionTarget = { kind: 'series', id: 42 }
const LIBRARY: DirectionTarget = { kind: 'library', id: 3 }
const UNREAD = 'Reading direction could not be read.'
const UNSAVED = 'Reading direction not saved.'

afterEach(() => {
  forgetDirectionSaves()
  vi.unstubAllGlobals()
})

/** Lets every answer given so far land and be drawn. */
const settle = () =>
  act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0))
  })

const chosen = (
  target: DirectionTarget,
  direction: Direction | null,
): DirectionEntry => ({ target, direction, revision: 1 })

/**
 * A server holding `entries`, which stores a save as the test answers it 204.
 * The choices are read at once unless `read` holds them.
 */
function serve(
  entries: DirectionEntry[] = [],
  read: () => Promise<unknown> = async () => {},
) {
  const saves: Array<{ target: DirectionTarget; direction: Direction | null }> =
    []
  const held: ReturnType<typeof deferred<Response>>[] = []
  vi.stubGlobal('fetch', async (input: string, init?: RequestInit) => {
    expect(input).toBe('/api/me/reading-direction')
    if (init?.method === 'PUT') {
      const { target, direction } = JSON.parse(String(init.body))
      saves.push({ target, direction })
      const answer = deferred<Response>()
      held.push(answer)
      return answer.promise
    }
    await read()
    return Response.json({ user_id: 7, entries })
  })
  const store = (index: number) => {
    const { target, direction } = saves[index]
    const key = JSON.stringify(target)
    entries = entries.filter((entry) => JSON.stringify(entry.target) !== key)
    entries.push(chosen(target, direction))
  }
  const answer = async (index: number, status: number) => {
    if (status === 204) store(index)
    held[index].resolve(new Response(status === 204 ? null : 'no', { status }))
    await settle()
  }
  /** Loses the answer to a save. */
  const lose = async (index: number) => {
    held[index].reject(new TypeError('Failed to fetch'))
    await settle()
  }
  return { saves, store, answer, lose }
}

const field = async (target: DirectionTarget = SERIES) => {
  const host = mount(<DirectionField target={target} />)
  await settle()
  return host
}

function selectIn(host: HTMLElement): HTMLSelectElement {
  const label = [...host.querySelectorAll('label')].find(
    (one) => one.querySelector('span')?.textContent === 'Reading direction',
  )
  if (!(label?.control instanceof HTMLSelectElement))
    throw new Error('no select labelled Reading direction')
  return label.control
}

/** The words the select shows. */
const shown = (host: HTMLElement) =>
  selectIn(host).selectedOptions[0]?.textContent

const alertIn = (host: HTMLElement) =>
  host.querySelector('[role="alert"]')?.textContent

const choose = (host: HTMLElement, words: string) =>
  act(async () => {
    const select = selectIn(host)
    select.selectedIndex = [...select.options].findIndex(
      (option) => option.textContent === words,
    )
    select.dispatchEvent(new Event('change', { bubbles: true }))
  })

describe('DirectionField', () => {
  it('offers Automatic, Right to left and Left to right, in that order', async () => {
    serve()
    const { options } = selectIn(await field())
    expect(
      [...options].map((option) => [option.value, option.textContent]),
    ).toEqual([
      ['', 'Automatic'],
      ['rtl', 'Right to left'],
      ['ltr', 'Left to right'],
    ])
  })

  it.each([
    ['Left to right', [chosen(LIBRARY, 'rtl'), chosen(SERIES, 'ltr')]],
    ['Right to left', [chosen(LIBRARY, 'ltr'), chosen(SERIES, 'rtl')]],
    ['Automatic', [chosen(LIBRARY, 'ltr')]],
    ['Automatic', [chosen(SERIES, null)]],
  ])('shows what is stored for its target: %s', async (words, entries) => {
    serve(entries)
    const host = await field()
    expect(selectIn(host).disabled).toBe(false)
    expect(shown(host)).toBe(words)
    expect(host.textContent).not.toContain(UNREAD)
  })

  it('takes no choice until the choices are read', async () => {
    const read = deferred<void>()
    serve([chosen(SERIES, 'ltr')], () => read.promise)
    const host = await field()
    expect(selectIn(host).disabled).toBe(true)
    expect(host.textContent).not.toContain(UNREAD)
    read.resolve()
    await settle()
    expect(selectIn(host).disabled).toBe(false)
    expect(shown(host)).toBe('Left to right')
  })

  it('says it could not be read, and takes no choice', async () => {
    serve([], () => Promise.reject(new TypeError('Failed to fetch')))
    const host = await field()
    const select = selectIn(host)
    expect(select.disabled).toBe(true)
    const note = select.getAttribute('aria-describedby')
    expect(document.getElementById(note ?? '')?.textContent).toBe(UNREAD)
  })

  it('shows a choice before its save is answered, and once it is stored', async () => {
    const { saves, answer } = serve([chosen(SERIES, 'rtl')])
    const host = await field()
    await choose(host, 'Left to right')
    expect(saves).toEqual([{ target: SERIES, direction: 'ltr' }])
    expect(shown(host)).toBe('Left to right')
    await answer(0, 204)
    expect(shown(host)).toBe('Left to right')
    expect(alertIn(host)).toBeUndefined()
  })

  it('clears the choice with Automatic', async () => {
    const { saves, answer } = serve([chosen(LIBRARY, 'rtl')])
    const host = await field(LIBRARY)
    await choose(host, 'Automatic')
    expect(saves).toEqual([{ target: LIBRARY, direction: null }])
    expect(shown(host)).toBe('Automatic')
    await answer(0, 204)
    expect(shown(host)).toBe('Automatic')
  })

  it('goes back to what is stored when a save is refused, and says so until a new choice', async () => {
    const { answer } = serve([chosen(SERIES, 'rtl')])
    const host = await field()
    await choose(host, 'Left to right')
    expect(alertIn(host)).toBeUndefined()
    await answer(0, 500)
    expect(shown(host)).toBe('Right to left')
    expect(alertIn(host)).toBe(UNSAVED)
    // Held, so the next book of the series opens by it and says so too.
    expect(unsavedDirection(SERIES)).toBe('ltr')

    await choose(host, 'Left to right')
    expect(alertIn(host)).toBeUndefined()
    await answer(1, 204)
    expect(shown(host)).toBe('Left to right')
    expect(alertIn(host)).toBeUndefined()
  })

  it.each([204, 500])(
    'ends on the second of two quick choices, the first answered %i',
    async (first) => {
      const { saves, answer } = serve()
      const host = await field()
      await choose(host, 'Left to right')
      await choose(host, 'Right to left')
      expect(shown(host)).toBe('Right to left')
      await answer(0, first)
      expect(shown(host)).toBe('Right to left')
      expect(alertIn(host)).toBeUndefined()
      expect(unsavedDirection(SERIES)).toBe('rtl')
      await answer(1, 204)
      expect(shown(host)).toBe('Right to left')
      expect(alertIn(host)).toBeUndefined()
      expect(saves.map(({ direction }) => direction)).toEqual(['ltr', 'rtl'])
    },
  )

  it('goes back to the first of two quick choices where only the second is refused', async () => {
    const { answer } = serve([chosen(SERIES, 'rtl')])
    const host = await field()
    await choose(host, 'Left to right')
    await choose(host, 'Automatic')
    await answer(0, 204)
    await answer(1, 500)
    expect(shown(host)).toBe('Left to right')
    expect(alertIn(host)).toBe(UNSAVED)
  })

  // `d` pressed in a reader that has closed since.
  it('goes back and says so when a choice made elsewhere is refused', async () => {
    const { answer } = serve([chosen(SERIES, 'rtl')])
    void saveDirection(SERIES, 'ltr')
    const host = await field()
    expect(shown(host)).toBe('Left to right')
    expect(alertIn(host)).toBeUndefined()
    await answer(0, 500)
    expect(shown(host)).toBe('Right to left')
    expect(alertIn(host)).toBe(UNSAVED)
  })

  it('shows a choice made elsewhere as it is made', async () => {
    serve([chosen(SERIES, 'rtl')])
    const host = await field()
    await act(async () => {
      void saveDirection(SERIES, 'ltr')
      void saveDirection(SERIES, null)
    })
    expect(shown(host)).toBe('Automatic')
    // Replaced while it waits, which sends nothing.
    await act(async () => void saveDirection(SERIES, 'ltr'))
    expect(shown(host)).toBe('Left to right')
  })

  /** The field on a page the slot hides under a reader and shows again. */
  const slot = (mode: 'visible' | 'hidden') => (
    <Activity mode={mode}>
      <DirectionField target={SERIES} />
    </Activity>
  )

  it('says so on the way back from a reader under which the save failed', async () => {
    const { answer } = serve([chosen(SERIES, 'rtl')])
    const host = mount(slot('visible'))
    await settle()
    await choose(host, 'Left to right')
    rerender(slot('hidden'))
    await answer(0, 500)
    rerender(slot('visible'))
    await settle()
    expect(shown(host)).toBe('Right to left')
    expect(alertIn(host)).toBe(UNSAVED)
  })

  it.each(['visible', 'hidden'] as const)(
    'says nothing more once a later choice is stored from a reader, the page %s',
    async (mode) => {
      const { answer } = serve()
      const host = mount(slot('visible'))
      await settle()
      await choose(host, 'Left to right')
      await answer(0, 500)
      expect(alertIn(host)).toBe(UNSAVED)
      rerender(slot(mode))
      await act(async () => void saveDirection(SERIES, 'rtl'))
      await answer(1, 204)
      rerender(slot('visible'))
      await settle()
      expect(shown(host)).toBe('Right to left')
      expect(alertIn(host)).toBeUndefined()
    },
  )

  it('says of a library’s failed choice on coming back to its page, and not at another’s', async () => {
    const { answer } = serve([chosen({ kind: 'library', id: 4 }, 'rtl')])
    const host = await field(LIBRARY)
    await choose(host, 'Left to right')
    rerender(<DirectionField target={{ kind: 'library', id: 4 }} />)
    await answer(0, 500)
    expect(alertIn(host)).toBeUndefined()
    expect(shown(host)).toBe('Right to left')
    rerender(<p>A book</p>)
    const back = await field(LIBRARY)
    expect(shown(back)).toBe('Automatic')
    expect(alertIn(back)).toBe(UNSAVED)
  })

  it.each([
    ['was stored after all', true, 'Left to right', undefined],
    ['was not stored', false, 'Right to left', UNSAVED],
  ])(
    'goes by the choices read again after a save is lost: it %s',
    async (_, landed, words, sentence) => {
      const { store, lose } = serve([chosen(SERIES, 'rtl')])
      const host = await field()
      await choose(host, 'Left to right')
      if (landed) store(0)
      await lose(0)
      await lose(1)
      expect(shown(host)).toBe(words)
      expect(alertIn(host)).toBe(sentence)
    },
  )

  it('does not say a save lost was not saved while the choices are read again', async () => {
    let read = deferred<void>()
    read.resolve()
    const { store, lose } = serve([chosen(SERIES, 'rtl')], () => read.promise)
    const host = await field()
    await choose(host, 'Left to right')
    store(0)
    read = deferred<void>()
    await lose(0)
    await lose(1)
    expect(shown(host)).toBe('Left to right')
    expect(alertIn(host)).toBeUndefined()
    read.resolve()
    await settle()
    expect(shown(host)).toBe('Left to right')
    expect(alertIn(host)).toBeUndefined()
    // Stored, so the next book of the series has nothing to say of it.
    expect(unsavedDirection(SERIES)).toBeUndefined()
  })

  it('keeps nothing of a failed choice past a sign-out', async () => {
    const { answer } = serve([chosen(SERIES, 'rtl')])
    const host = await field()
    await choose(host, 'Left to right')
    await answer(0, 500)
    expect(alertIn(host)).toBe(UNSAVED)
    await act(async () => forgetDirectionSaves())
    expect(alertIn(host)).toBeUndefined()
    expect(shown(host)).toBe('Right to left')
  })

  it('shows what is stored once a sign-out drops a save still out', async () => {
    serve([chosen(SERIES, 'rtl')])
    const host = await field()
    await choose(host, 'Left to right')
    await act(async () => forgetDirectionSaves())
    expect(shown(host)).toBe('Right to left')
  })

  it('is above View’s Reset, which leaves it alone', async () => {
    const { saves } = serve([chosen(SERIES, 'ltr')])
    const reset = vi.fn()
    const host = mount(
      <MemoryRouter>
        <BrowseControlsContext.Provider value={{ change: () => {}, reset }}>
          <ViewMenu keys={['panel']}>
            <DirectionField target={SERIES} />
          </ViewMenu>
        </BrowseControlsContext.Provider>
      </MemoryRouter>,
    )
    await settle()
    const rows = [...host.querySelectorAll('.view-panel :is(select, button)')]
    expect(rows.indexOf(selectIn(host))).toBe(1)
    const button = host.querySelector<HTMLButtonElement>('.view-reset')
    expect(rows.indexOf(button as Element)).toBe(2)
    await act(async () => button?.click())
    await settle()
    expect(reset).toHaveBeenCalledOnce()
    expect(saves).toEqual([])
    expect(shown(host)).toBe('Left to right')
  })
})
