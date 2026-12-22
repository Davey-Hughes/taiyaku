import { describe, expect, it } from 'vitest'
import { placeAt } from '../src/arrangementDrag'
import {
  type EditItem,
  type Place,
  placesFor,
  type RowRef,
} from '../src/arrangementEdit'

// [Manga [11, 12], 15, Ebooks [], 14]
const items: EditItem[] = [
  { kind: 'group', key: 'g7', id: 7, name: 'Manga', libraries: [11, 12] },
  { kind: 'library', id: 15 },
  { kind: 'group', key: 'g8', id: 8, name: 'Ebooks', libraries: [] },
  { kind: 'library', id: 14 },
]

const LIGHT_NOVELS: RowRef = { kind: 'library', id: 14 }

/**
 * Every slot of `items` with Light Novels taken out, top to bottom: the
 * places `placesFor` gives, each beside where it might be drawn.
 */
const SLOTS: { place: Place; y: number }[] = [
  { place: { index: 0 }, y: 20 },
  { place: { group: 'g7', index: 0 }, y: 70 },
  { place: { group: 'g7', index: 1 }, y: 110 },
  { place: { group: 'g7', index: 2 }, y: 150 },
  { place: { index: 1 }, y: 160 },
  { place: { index: 2 }, y: 200 },
  { place: { group: 'g8', index: 0 }, y: 250 },
  { place: { index: 3 }, y: 260 },
]

describe('placeAt', () => {
  it('reads the slots the model offers', () => {
    expect(SLOTS.map((slot) => slot.place)).toEqual(
      placesFor(items, LIGHT_NOVELS),
    )
  })

  it('gives the first slot above them all, and the last below them all', () => {
    expect(placeAt(items, LIGHT_NOVELS, -500, SLOTS)).toEqual({ index: 0 })
    expect(placeAt(items, LIGHT_NOVELS, 900, SLOTS)).toEqual({ index: 3 })
  })

  it.each([
    [89, { group: 'g7', index: 0 }],
    [91, { group: 'g7', index: 1 }],
    [129, { group: 'g7', index: 1 }],
    [131, { group: 'g7', index: 2 }],
    // Out of the group at its foot, and into an empty one.
    [156, { index: 1 }],
    [226, { group: 'g8', index: 0 }],
    [256, { index: 3 }],
  ])('gives the nearer of two slots: at %i', (y, place) => {
    expect(placeAt(items, LIGHT_NOVELS, y, SLOTS)).toEqual(place)
  })

  it('gives a group a top-level slot only, dragged across a group’s libraries', () => {
    const ebooks: RowRef = { kind: 'group', key: 'g8' }
    expect(placeAt(items, ebooks, 70, SLOTS)).toEqual({ index: 0 })
    expect(placeAt(items, ebooks, 110, SLOTS)).toEqual({ index: 1 })
    expect(placeAt(items, ebooks, 150, SLOTS)).toEqual({ index: 1 })
    expect(placeAt(items, ebooks, 250, SLOTS)).toEqual({ index: 3 })
  })
})
