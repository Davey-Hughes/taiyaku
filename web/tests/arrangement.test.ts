import { describe, expect, it } from 'vitest'
import {
  type ArrangementItem,
  GROUP_LIMIT,
  groupNameRefusal,
  groupOf,
  type SavedItem,
  saveRefusal,
  sidebarRows,
  trimName,
} from '../src/arrangement'
import type { LibraryEntry } from '../src/library'

const library = (id: number): LibraryEntry => ({
  id,
  name: `Library ${id}`,
  scanned: true,
})
const libraries = (...ids: number[]) => ids.map(library)

/**
 * Each row as a short string: `g5[1,2]` for a group, `3` for a library,
 * `^3` for one drawn after a group.
 */
const shape = (rows: ReturnType<typeof sidebarRows>) =>
  rows.map((row) =>
    row.kind === 'group'
      ? `g${row.id}[${row.libraries.map((one) => one.id).join(',')}]`
      : `${row.afterGroup ? '^' : ''}${row.library.id}`,
  )

describe('sidebarRows', () => {
  it('every listed library is drawn once', () => {
    const arrangement: ArrangementItem[] = [
      { kind: 'group', id: 5, name: 'Five', libraries: [1] },
      { kind: 'library', id: 1 },
    ]
    expect(shape(sidebarRows(libraries(1, 2, 3), arrangement))).toEqual([
      'g5[1]',
      '^2',
      '3',
    ])
  })

  it('a status without an arrangement draws every library at the top level', () => {
    expect(shape(sidebarRows(libraries(3, 1, 2), undefined))).toEqual([
      '3',
      '1',
      '2',
    ])
  })

  it('sets afterGroup only after a drawn group', () => {
    const arrangement: ArrangementItem[] = [
      { kind: 'library', id: 1 },
      { kind: 'group', id: 6, name: 'Six', libraries: [2] },
      { kind: 'library', id: 3 },
      { kind: 'group', id: 7, name: 'Empty', libraries: [] },
      { kind: 'library', id: 4 },
      { kind: 'group', id: 8, name: 'Hidden', libraries: [99] },
      { kind: 'library', id: 5 },
      { kind: 'group', id: 9, name: 'Nine', libraries: [6] },
    ]
    expect(
      shape(sidebarRows(libraries(1, 2, 3, 4, 5, 6, 10), arrangement)),
    ).toEqual(['1', 'g6[2]', '^3', '4', '5', 'g9[6]', '^10'])
  })
})

describe('groupOf', () => {
  const arrangement: ArrangementItem[] = [
    { kind: 'group', id: 5, name: 'Five', libraries: [1, 99, 2] },
    { kind: 'group', id: 6, name: 'Empty', libraries: [] },
    { kind: 'library', id: 3 },
  ]

  it('answers a group as the sidebar draws it', () => {
    expect(groupOf(libraries(1, 2, 3), arrangement, 5)).toEqual({
      id: 5,
      name: 'Five',
      libraries: libraries(1, 2),
    })
  })

  it('answers no group the sidebar leaves out, or that is not there', () => {
    expect(groupOf(libraries(1, 2, 3), arrangement, 6)).toBeUndefined()
    expect(groupOf(libraries(1, 2, 3), arrangement, 3)).toBeUndefined()
    expect(groupOf(libraries(1, 2, 3), undefined, 5)).toBeUndefined()
  })
})

describe('trimName', () => {
  it('keeps U+FEFF and strips U+0085 and U+3000', () => {
    expect(trimName('\u{85}\u{3000} Books \u{3000}\u{85}')).toBe('Books')
    expect(trimName('\u{FEFF}Books\u{FEFF}')).toBe('\u{FEFF}Books\u{FEFF}')
  })
})

describe('groupNameRefusal', () => {
  it("names the other group's name as trimmed", () => {
    expect(groupNameRefusal('manga', ['Ebooks', ' Manga\t'])).toBe(
      'a group is already called `Manga`',
    )
  })

  it('answers nothing for a name no other group holds', () => {
    expect(groupNameRefusal(' Äpfel ', ['äpfel', 'Manga'])).toBeUndefined()
  })
})

describe('saveRefusal', () => {
  // Each save breaks two rules; the server answers the one it checks first.
  it('answers a group listed twice before its name', () => {
    expect(
      saveRefusal([
        { kind: 'group', id: 7, name: 'Manga', libraries: [] },
        { kind: 'group', id: 7, name: ' ', libraries: [] },
      ]),
    ).toBe('group 7 is listed more than once')
  })

  it("answers a group's name before the libraries in it", () => {
    expect(
      saveRefusal([
        { kind: 'library', id: 1 },
        { kind: 'group', name: '', libraries: [1] },
      ]),
    ).toBe('a group needs a name')
  })

  it('answers the group count before a group listed twice', () => {
    const groups: SavedItem[] = Array.from(
      { length: GROUP_LIMIT },
      (_, at) => ({
        kind: 'group',
        id: at + 1,
        name: String(at + 1),
        libraries: [],
      }),
    )
    expect(
      saveRefusal([
        ...groups,
        { kind: 'group', id: 1, name: 'Again', libraries: [] },
      ]),
    ).toBe(`an arrangement holds at most ${GROUP_LIMIT} groups`)
  })
})
