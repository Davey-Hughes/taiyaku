/**
 * Moving a row of Account → Libraries by pointer, mouse and touch alike
 * (`docs/superpowers/specs/2026-12-18-library-groups-design.md`, "Editor"
 * under "Web"): the place a pointer is at, and the press on a handle by
 * which a row is taken up, carried and let go. On pointer events, since
 * native drag and drop does not work dependably with touch. The editor
 * (`LibraryArrangement.tsx`) holds the lift and draws it.
 */
import {
  type PointerEvent as ReactPointerEvent,
  useEffect,
  useLayoutEffect,
  useRef,
} from 'react'
import { flushSync } from 'react-dom'
import {
  type EditItem,
  type Place,
  placesFor,
  type RowRef,
  refOf,
} from './arrangementEdit'

/** A place, and where the pointer is with the row drawn there. */
export interface Slot {
  place: Place
  y: number
}

/** A row in the pointer's hand: drawn over the list, its room at `place`. */
export interface Carried {
  /** The row's box within the list, as it was taken up. */
  box: { top: number; left: number; width: number; height: number }
  /** How far down from there it has been carried. */
  by: number
  /** Where it lands if it is let go now. */
  place: Place
}

/** How far a press travels, in CSS pixels, before it is a drag and no click. */
const DRAG_SLOP = 4

const placeKey = ({ group, index }: Place) => JSON.stringify([group, index])

/** Of the slots `row` may take, the place of the one nearest `y`. */
export function placeAt(
  items: readonly EditItem[],
  row: RowRef,
  y: number,
  slots: readonly Slot[],
): Place {
  const permitted = new Set(placesFor(items, row).map(placeKey))
  return slots
    .filter((slot) => permitted.has(placeKey(slot.place)))
    .reduce((best, slot) =>
      Math.abs(slot.y - y) < Math.abs(best.y - y) ? slot : best,
    ).place
}

/**
 * The place inside the empty group whose box, as it is drawn now, has a
 * pointer at `clientY` over it, where `row` is a library. A group with no
 * library but `row` is empty. Its one slot lies at the box's foot, so by the
 * nearest slot alone its name would mean the place before it. The box is
 * read afresh each time: it moves and grows as the room does.
 */
function emptyGroupAt(
  { drawn }: DragEditor,
  items: readonly EditItem[],
  row: RowRef,
  clientY: number,
): Place | undefined {
  if (row.kind === 'group') return undefined
  for (const item of items) {
    if (item.kind === 'library' || item.libraries.some((id) => id !== row.id))
      continue
    const box = drawn(refOf(item))?.getBoundingClientRect()
    if (box !== undefined && clientY >= box.top && clientY < box.bottom)
      return { group: item.key, index: 0 }
  }
  return undefined
}

/** What the editor hands the presses on its handles, as it last drew. */
interface DragEditor {
  /** The arrangement as the document holds its rows. */
  items: readonly EditItem[]
  /** Whether a row is in a pointer's hand. */
  carrying: boolean
  list: () => HTMLElement | null
  /** The element `row` is drawn as, where it is drawn. */
  drawn: (row: RowRef) => HTMLElement | null | undefined
  /** `row` is about to be taken up: any other lifted row goes back. */
  onTake: (row: RowRef) => void
  onCarry: (row: RowRef, carried: Carried) => void
  onDrop: (row: RowRef, place: Place) => void
  onPutBack: () => void
}

/** A row as it is taken up, every `y` from the top of the list. */
interface Hold {
  items: readonly EditItem[]
  box: Carried['box']
  /** Where the press began. */
  from: number
  /** How far the pointer is from the row, where it is not over it. */
  aside: number
  slots: Slot[]
}

/**
 * `row` taken up by a press at `clientY`, the slots it may take measured as
 * they stand. In each the row's top is one gap below what is above the
 * slot, once the room the row leaves has closed up, and the pointer is as
 * far below that as it is below the row's top now: so the nearest slot is
 * the one the row itself is nearest, whatever its height. Measured from the
 * list's top, since the page can scroll under the drag.
 */
function takeUp(
  { items, list: listOf, drawn }: DragEditor,
  row: RowRef,
  clientY: number,
): Hold | undefined {
  const list = listOf()
  const own = drawn(row)
  if (list === null || !own) return undefined
  const origin = list.getBoundingClientRect()
  const box = own.getBoundingClientRect()
  const gap = Number.parseFloat(getComputedStyle(list).rowGap) || 0
  const under = (above: Element) => {
    const { bottom } = above.getBoundingClientRect()
    const closed = bottom > box.top ? box.height + gap : 0
    return bottom - closed + gap - origin.top
  }
  const others = (rows: Element) =>
    [...rows.children].filter((one) => one !== own)
  const top = ({ group, index }: Place) => {
    if (group === undefined)
      return index === 0 ? 0 : under(others(list)[index - 1])
    // A group is drawn as its handle, its own line, then the list of its
    // libraries.
    const [, line, libraries] =
      drawn({ kind: 'group', key: group })?.children ?? []
    return under(index === 0 ? line : others(libraries)[index - 1])
  }
  return {
    items,
    box: {
      top: box.top - origin.top,
      left: box.left - origin.left,
      width: box.width,
      height: box.height,
    },
    from: clientY - origin.top,
    // Another row, put back as this one is taken up, can move it from under
    // the pointer. It is then as if held by its middle.
    aside:
      clientY >= box.top && clientY < box.bottom
        ? 0
        : clientY - box.top - box.height / 2,
    slots: placesFor(items, row).map((place) => ({
      place,
      y: top(place) + clientY - box.top,
    })),
  }
}

/**
 * The `pointerdown` of each row's handle. The rest of the press is heard on
 * the window, since a conflict can take away the handle it began on. A lift
 * the editor has ended itself, for a conflict, Escape or focus leaving, is
 * no longer the press's to carry or to drop.
 */
export function useRowDrag(editor: DragEditor) {
  const latest = useRef(editor)
  useLayoutEffect(() => {
    latest.current = editor
  })
  /** The press that stands, if one does: another waits for it to end. */
  const press = useRef<AbortController>(undefined)
  // Left behind with the page, the press must not drop the row and save.
  useEffect(() => () => press.current?.abort(), [])

  return (row: RowRef) => (down: ReactPointerEvent<HTMLElement>) => {
    if (down.button !== 0 || !down.isPrimary || press.current) return
    const handle = down.currentTarget
    const { pointerId, clientX, clientY } = down
    const heard = new AbortController()
    press.current = heard
    let hold: Hold | undefined
    /** Where the pointer last carried the row, and the place it had there. */
    let shown: { y: number; place: Place } | undefined

    const end = () => {
      heard.abort()
      press.current = undefined
    }
    const carriedTo = (y: number, hold: Hold) => {
      const { items, box, from, aside, slots } = hold
      const at = y - (latest.current.list()?.getBoundingClientRect().top ?? 0)
      const place =
        emptyGroupAt(latest.current, items, row, y - aside) ??
        placeAt(items, row, at, slots)
      return { box, by: at - from, place }
    }
    const carry = (y: number, taken: Hold) => {
      const carried = carriedTo(y, taken)
      shown = { y, place: carried.place }
      latest.current.onCarry(row, carried)
    }
    const onUp = (event: PointerEvent) => {
      if (event.pointerId !== pointerId) return
      end()
      if (hold === undefined || !latest.current.carrying) return
      // Let go with the pointer where it was, the row lands in the room
      // shown, though the page may have been scrolled under it since.
      const { place } =
        shown?.y === event.clientY ? shown : carriedTo(event.clientY, hold)
      latest.current.onDrop(row, place)
    }
    const onMove = (event: PointerEvent) => {
      if (event.pointerId !== pointerId) return
      // A release can go unheard, as under a context menu, or come while
      // another button is held, which sends a move and no `pointerup`.
      if ((event.buttons & 1) === 0) {
        onUp(event)
        return
      }
      if (hold !== undefined) {
        if (latest.current.carrying) carry(event.clientY, hold)
        return
      }
      const travelled = Math.hypot(
        event.clientX - clientX,
        event.clientY - clientY,
      )
      if (travelled < DRAG_SLOP) return
      // A finger's press moves no focus, nor does Safari's on a button, so
      // what leaving the old focus sets off comes here: a name saved, a row
      // the keys had lifted put back. It is drawn before the row is measured
      // and carried, or the row would be taken up from what it replaced.
      flushSync(() => {
        latest.current.onTake(row)
        // Escape is heard there.
        handle.focus({ preventScroll: true })
      })
      const taken = takeUp(latest.current, row, clientY)
      if (taken === undefined) {
        end()
        return
      }
      hold = taken
      try {
        handle.setPointerCapture(pointerId)
      } catch {
        // The pointer is no longer active, or a test made it up. Without
        // capture only a release outside the window goes unheard.
      }
      // Drawn at once, so that the next event finds the row in hand.
      flushSync(() => carry(event.clientY, taken))
    }
    const onCancel = (event: PointerEvent) => {
      if (event.pointerId !== pointerId) return
      end()
      if (hold !== undefined && latest.current.carrying)
        latest.current.onPutBack()
    }
    const { signal } = heard
    window.addEventListener('pointermove', onMove, { signal })
    window.addEventListener('pointerup', onUp, { signal })
    window.addEventListener('pointercancel', onCancel, { signal })
  }
}
