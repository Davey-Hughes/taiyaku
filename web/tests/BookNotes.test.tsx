import { act } from 'react'
import { afterEach, describe, expect, it, onTestFinished, vi } from 'vitest'
import type { Book } from '../src/book'
import { NoteEditor, NoteList, SelectionBar } from '../src/BookNotes.tsx'
import type { Note } from '../src/notes'
import { noteColour } from '../src/palette'
import { typeInto } from './support/input'
import { mount, rerender } from './support/mount'

const book: Book = {
  title: 'T',
  hub: 'en',
  editions: {
    en: {
      label: 'English',
      language: 'en',
      blocks: [
        { text: 'One two three.', heading: false, sentences: [[0, 14]] },
        { text: 'Four five.', heading: false, sentences: [[0, 10]] },
      ],
    },
    ko: {
      label: 'Korean',
      language: 'ko',
      blocks: [{ text: '하나 둘.', heading: false, sentences: [[0, 5]] }],
    },
  },
  alignments: [],
}

const note = (over: Partial<Note>): Note => ({
  id: 'n',
  edition: 'en',
  slot: 0,
  body: '',
  created: '2026-11-15T10:00:00.000Z',
  updated: '2026-11-15T10:00:00.000Z',
  ...over,
})

describe('NoteEditor', () => {
  it('rings the usual colour for a note that names none, and quotes nothing where its block is gone', () => {
    const host = mount(
      <NoteEditor
        book={book}
        note={note({ slot: 9 })}
        onChange={vi.fn()}
        onDelete={vi.fn()}
        onClose={vi.fn()}
      />,
    )
    expect(
      host.querySelector('[aria-pressed="true"]')?.getAttribute('aria-label'),
    ).toBe('amber')
    expect(host.querySelector('.book-note-quote')).toBeNull()
  })

  it('writes nothing on leaving a box whose words did not change', () => {
    const onChange = vi.fn()
    const host = mount(
      <NoteEditor
        book={book}
        note={note({ body: 'same' })}
        onChange={onChange}
        onDelete={vi.fn()}
        onClose={vi.fn()}
      />,
    )
    const box = host.querySelector('textarea') as HTMLTextAreaElement
    act(() => box.focus())
    act(() => box.blur())
    expect(onChange).not.toHaveBeenCalled()
  })

  it('dates the words by when they were typed, not by when the box is left', async () => {
    vi.useFakeTimers({ toFake: ['Date'] })
    onTestFinished(() => {
      vi.useRealTimers()
    })
    vi.setSystemTime('2026-12-29T10:00:00Z')
    const onChange = vi.fn()
    const onTyped = vi.fn()
    const host = mount(
      <NoteEditor
        book={book}
        note={note({})}
        onTyped={onTyped}
        onChange={onChange}
        onDelete={vi.fn()}
        onClose={vi.fn()}
      />,
    )
    const box = host.querySelector('textarea') as HTMLTextAreaElement
    act(() => box.focus())
    await typeInto(box, 'typed')
    vi.setSystemTime('2026-12-29T12:00:00Z')
    act(() => box.blur())
    const at = '2026-12-29T10:00:00.000Z'
    expect(onTyped.mock.lastCall).toEqual(['typed', at])
    expect(onChange.mock.lastCall?.[0]).toMatchObject({
      body: 'typed',
      updated: at,
    })
  })

  it('dates words no earlier than a colour picked after them', async () => {
    vi.useFakeTimers({ toFake: ['Date'] })
    onTestFinished(() => {
      vi.useRealTimers()
    })
    vi.setSystemTime('2026-12-29T10:00:00Z')
    const onChange = vi.fn()
    const host = mount(editing({}, onChange))
    const box = host.querySelector('textarea') as HTMLTextAreaElement
    await typeInto(box, 'typed')
    vi.setSystemTime('2026-12-29T10:00:05Z')
    rerender(
      editing({ color: 'rose', updated: '2026-12-29T10:00:05.000Z' }, onChange),
    )
    expect(onChange.mock.lastCall?.[0]).toMatchObject({
      body: 'typed',
      color: 'rose',
      updated: '2026-12-29T10:00:05.000Z',
    })
  })

  /** The editor on this note, its changes handed to `onChange`. */
  const editing = (over: Partial<Note>, onChange = vi.fn()) => (
    <NoteEditor
      book={book}
      note={note(over)}
      onChange={onChange}
      onDelete={vi.fn()}
      onClose={vi.fn()}
    />
  )

  it('takes up words changed from outside, an undo and a redo of its own among them', async () => {
    const onChange = vi.fn()
    const host = mount(editing({ body: '' }, onChange))
    const box = host.querySelector('textarea') as HTMLTextAreaElement
    act(() => box.focus())
    await typeInto(box, 'mine')
    act(() => box.blur())
    expect(onChange).toHaveBeenCalledTimes(1)
    expect(onChange.mock.calls[0][0]).toMatchObject({ body: 'mine' })
    rerender(editing({ body: 'mine' }, onChange))
    expect(host.querySelector('textarea')).toBe(box)
    expect(box.value).toBe('mine')
    rerender(editing({ body: '' }, onChange))
    expect(box.value).toBe('')
    rerender(editing({ body: 'mine' }, onChange))
    expect(box.value).toBe('mine')
    rerender(editing({ body: 'theirs' }, onChange))
    expect(box.value).toBe('theirs')
    act(() => box.focus())
    act(() => box.blur())
    expect(onChange).toHaveBeenCalledTimes(1)
  })

  it('writes words typed and not yet written over a change to the note, once, keeping the box', async () => {
    const onChange = vi.fn()
    const host = mount(editing({ body: 'first' }, onChange))
    const box = host.querySelector('textarea') as HTMLTextAreaElement
    act(() => box.focus())
    await typeInto(box, 'first and more')
    const theirs = { body: 'theirs', color: 'sky', updated: 'later' }
    rerender(editing(theirs, onChange))
    expect(host.querySelector('textarea')).toBe(box)
    expect(box.value).toBe('first and more')
    expect(onChange).toHaveBeenCalledTimes(1)
    expect(onChange.mock.calls[0][0]).toMatchObject({
      body: 'first and more',
      color: 'sky',
    })
    rerender(editing(onChange.mock.calls[0][0], onChange))
    act(() => box.blur())
    rerender(null)
    expect(onChange).toHaveBeenCalledTimes(1)
  })

  it('writes the words once where the panel goes before it is drawn with them', async () => {
    const onChange = vi.fn()
    const host = mount(editing({}, onChange))
    const box = host.querySelector('textarea') as HTMLTextAreaElement
    act(() => box.focus())
    await typeInto(box, 'mine')
    act(() => box.blur())
    rerender(null)
    expect(onChange).toHaveBeenCalledTimes(1)
  })
})

describe('NoteList', () => {
  it('runs in book order: by edition, then block, then where a highlight starts', () => {
    const notes = [
      note({ id: 'k', edition: 'ko', slot: 0 }),
      note({ id: 'late', slot: 0, text: { start: 8, end: 13 } }),
      note({ id: 'b', slot: 1, body: 'said' }),
      note({ id: 'early', slot: 0, text: { start: 0, end: 3 } }),
      note({ id: 'whole', slot: 0 }),
    ]
    const onOpen = vi.fn()
    const host = mount(
      <NoteList
        book={book}
        notes={notes}
        ready
        failed={false}
        onOpen={onOpen}
        onClose={vi.fn()}
        onExport={vi.fn()}
      />,
    )
    const rows = [...host.querySelectorAll('li button')]
    expect(rows.map((row) => row.textContent)).toEqual([
      'One',
      'One two three.',
      'three',
      'Four five.said',
      '하나 둘.',
    ])
    act(() => (rows[4] as HTMLElement).click())
    expect(onOpen).toHaveBeenCalledWith(notes[0])
  })

  /** The list of these notes, read. */
  const listed = (notes: Note[], onOpen = vi.fn()) =>
    mount(
      <NoteList
        book={book}
        notes={notes}
        ready
        failed={false}
        onOpen={onOpen}
        onClose={vi.fn()}
        onExport={vi.fn()}
      />,
    )
  const rowsIn = (host: HTMLElement) =>
    [...host.querySelectorAll<HTMLButtonElement>('li button')].map((row) => [
      row.textContent,
      row.disabled,
    ])

  it('lists a note on an edition the book does not hold after the rest, disabled, and says so', () => {
    const onOpen = vi.fn()
    const host = listed(
      [
        // An edition named as something every object has is still not one.
        note({ id: 'own', edition: 'toString', body: 'no edition' }),
        note({ id: 'later', edition: 'scan', slot: 4, body: 'a page' }),
        note({ id: 'plain', edition: 'scan', slot: 3, color: 'sky' }),
        note({ id: 'mark', edition: 'scan', slot: 2 }),
        note({ id: 'k', edition: 'ko' }),
        note({ id: 'b', slot: 1, body: 'said' }),
      ],
      onOpen,
    )
    expect(rowsIn(host)).toEqual([
      ['Four five.said', false],
      ['하나 둘.', false],
      ['scan slot 3 · not in this bookempty', true],
      ['scan slot 4 · not in this bookempty', true],
      ['scan slot 5 · not in this booka page', true],
      ['toString slot 1 · not in this bookno edition', true],
    ])
    // Their colours tell apart what is drawn, as they do in the page's list.
    const dots = host.querySelectorAll<HTMLElement>('li [aria-hidden]')
    expect([...dots].map((dot) => dot.style.background)).toEqual(
      [undefined, 'sky', undefined, undefined].map((c) => noteColour(c).tab),
    )
    for (const row of host.querySelectorAll<HTMLElement>('li button:disabled'))
      act(() => row.click())
    expect(onOpen).not.toHaveBeenCalled()
  })

  it('lists the notes of a work whose every note is on an edition the book does not hold', () => {
    const host = listed([note({ id: 'scan', edition: 'scan', body: 'a page' })])
    expect(rowsIn(host)).toEqual([
      ['scan slot 1 · not in this booka page', true],
    ])
    expect(host.textContent).not.toContain('No notes yet')
  })

  it('says there are no notes yet where the work has none', () => {
    const host = listed([])
    expect(rowsIn(host)).toEqual([])
    expect(host.textContent).toContain('No notes yet')
  })
})

describe('SelectionBar', () => {
  afterEach(() => vi.restoreAllMocks())

  /** Where a 300 by 50 bar is set, in a 1024 by 768 window, for a selection `near`. */
  function placed(
    near: { left: number; top: number; right: number; bottom: number },
    vertical: boolean,
  ) {
    expect([window.innerWidth, window.innerHeight]).toEqual([1024, 768])
    vi.spyOn(HTMLElement.prototype, 'getBoundingClientRect').mockReturnValue(
      new DOMRect(0, 0, 300, 50),
    )
    const host = mount(
      <SelectionBar
        near={near}
        vertical={vertical}
        onHighlight={() => {}}
        onNote={() => {}}
        onLookUp={() => {}}
      />,
    )
    const bar = host.querySelector<HTMLElement>('.book-selection-bar')
    expect(bar?.style.visibility).toBe('')
    return [bar?.style.left, bar?.style.top]
  }

  it('sits under a horizontal selection, or over it at the bottom', () => {
    expect(
      placed({ left: 100, top: 200, right: 160, bottom: 220 }, false),
    ).toEqual(['100px', '228px'])
    expect(
      placed({ left: 100, top: 700, right: 160, bottom: 720 }, false),
    ).toEqual(['100px', '642px'])
  })

  it('sits left of a vertical selection, or right of it at the left edge', () => {
    expect(
      placed({ left: 900, top: 80, right: 920, bottom: 700 }, true),
    ).toEqual(['592px', '80px'])
    expect(
      placed({ left: 100, top: 80, right: 120, bottom: 700 }, true),
    ).toEqual(['128px', '80px'])
  })

  it('is held inside the window', () => {
    expect(
      placed({ left: 1000, top: 760, right: 1020, bottom: 766 }, false),
    ).toEqual(['716px', '702px'])
  })
})
