/**
 * Account → Libraries: this account's groups and order of the libraries in
 * its sidebar, edited where they are drawn
 * (`docs/superpowers/specs/2026-12-18-library-groups-design.md`, "Editor"
 * under "Web"). Every row has one handle. By keyboard, Space or Enter lifts
 * the row and drops it, as a screen reader's click does, the arrows step it
 * through the places `placesFor` offers, and Escape puts it back, while a
 * polite region says where it is. By pointer the handle drags it
 * (`arrangementDrag.ts`). A drop saves and a step never does
 * (`useArrangementSaves`).
 */
import {
  type FocusEvent,
  type FormEvent,
  type KeyboardEvent,
  type MouseEvent,
  type ReactElement,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from 'react'
import { flushSync } from 'react-dom'
import {
  type Arrangement,
  groupNameRefusal,
  saveRefusal,
  trimName,
} from './arrangement'
import { type Carried, useRowDrag } from './arrangementDrag'
import {
  describePlace,
  type EditGroup,
  type EditItem,
  holds,
  moveTo,
  type RowRef,
  refOf,
  renamed,
  shapeOf,
  standIn,
  step,
  toSave,
  withNewGroup,
  withoutGroup,
} from './arrangementEdit'
import { focusLeaves } from './focusLeaves'
import type { LibraryEntry, LibraryStatus } from './library'
import { reasonOf } from './message'
import { LIBRARY_ARRANGEMENT, LIBRARY_STATUS } from './pageReads'
import { PageLoading, Row, Section } from './settingsLayout'
import { useDocumentPaint } from './shell'
import { type SaveStatus, useArrangementSaves } from './useArrangementSaves'
import { usePage } from './usePage'

const DESCRIPTION =
  'The order and groups of the libraries in your sidebar. Each account arranges its own.'

const LIFTED = 'Arrow keys move it, Space drops it, Escape puts it back.'

/** The longest sentence of the editor's own, whose room the status line keeps. */
const CHANGED_ELSEWHERE =
  'These libraries were changed elsewhere, so this shows them as they are now.'

function statusWords(status: SaveStatus): string {
  if (status === 'idle') return ''
  if (status === 'saving') return 'Saving…'
  if (status === 'saved') return 'Saved.'
  if (status === 'changed-elsewhere') return CHANGED_ELSEWHERE
  return status.notSaved === undefined
    ? 'This change was not saved.'
    : `This change was not saved: ${status.notSaved}.`
}

/**
 * The section, drawn on the Account page and not in the reader's panel (the
 * spec's call 6). `held` draws nothing while the page waits for the rest of
 * its reads: mounted all the same, the section sends its reads with the
 * page's, which joins them, and the page draws every section at once.
 */
export function LibraryArrangementSection({
  held = false,
}: {
  held?: boolean
}) {
  const {
    ready,
    answers: [arrangement, status],
    failures,
    loadingDrawn,
  } = usePage<[Arrangement, LibraryStatus]>([
    LIBRARY_ARRANGEMENT,
    LIBRARY_STATUS,
  ])
  if (held) return null
  return (
    <Section level={2} title="Libraries" description={DESCRIPTION}>
      {!ready ? (
        <PageLoading drawn={loadingDrawn} />
      ) : arrangement === undefined || status === undefined ? (
        <p className="why">
          {`The arrangement was not loaded: ${reasonOf(failures[0] ?? failures[1])}`}
        </p>
      ) : (
        <Editor initial={arrangement} libraries={status.libraries} />
      )}
    </Section>
  )
}

/** A lifted row, and the arrangement it was lifted from. */
interface Lift {
  row: RowRef
  from: EditItem[]
  /**
   * The arrangement drawn: the row where the keys have stepped it, or where
   * a pointer took it up. A pointer's row stays there in the document until
   * it is dropped, since an element moved to another list is made anew.
   */
  items: EditItem[]
  /** Where a pointer has the row, while one does. */
  carried?: Carried
}

const rowKey = (row: RowRef) =>
  row.kind === 'library' ? `l${row.id}` : `g:${row.key}`

const sameRow = (a: RowRef, b: RowRef) => rowKey(a) === rowKey(b)

const groupsOf = (items: readonly EditItem[]) =>
  items.filter((item): item is EditGroup => item.kind === 'group')

/**
 * `rows` with the room a carried row would land in, `height` tall, at slot
 * `index` as it is counted without that row, which is `own` where this list
 * holds it.
 */
function withRoom(
  rows: ReactElement[],
  own: string,
  index: number,
  height: number,
): ReactElement[] {
  const held = rows.findIndex((row) => row.key === own)
  return rows.toSpliced(
    held >= 0 && held < index ? index + 1 : index,
    0,
    <li
      key="room"
      className="arrangement-placeholder"
      aria-hidden="true"
      style={{ height }}
    />,
  )
}

function Editor({
  initial,
  libraries,
}: {
  initial: Arrangement
  libraries: readonly LibraryEntry[]
}) {
  const { items, status, commit } = useArrangementSaves(initial)
  // Held as `Account` holds its forms: before React can handle them, Enter
  // in the New group box would send a native GET, and no box's typing is kept.
  const hydrating = useDocumentPaint()
  const names = useMemo(
    () => new Map(libraries.map((library) => [library.id, library.name])),
    [libraries],
  )
  const [lift, setLift] = useState<Lift>()
  const [said, setSaid] = useState('')
  /**
   * A name refused here, shown until the saves' status next changes. `n`
   * tells two refusals in the same words apart.
   */
  const [refusal, setRefusal] = useState<{
    words: string
    over: SaveStatus
    n: number
  }>()
  /**
   * The row whose handle takes focus, or the New group box where none.
   * `still` scrolls nothing for it: the row is under the pointer already.
   */
  const [focusOn, setFocusOn] = useState<{
    row: RowRef | undefined
    still?: boolean
  }>()
  const [newName, setNewName] = useState('')
  const handles = useRef(new Map<string, HTMLButtonElement>())
  const list = useRef<HTMLOListElement>(null)
  const newBox = useRef<HTMLInputElement>(null)
  const made = useRef(0)
  const refusals = useRef(0)
  /** Whether a handle was pressed by a pointer, whose click is to come. */
  const pressed = useRef(false)
  const now = useRef({ lift, items })
  useLayoutEffect(() => {
    now.current = { lift, items }
  })

  // A row that changes parent is drawn anew, and its handle with it.
  useLayoutEffect(() => {
    if (focusOn === undefined) return
    const target =
      focusOn.row === undefined
        ? newBox.current
        : handles.current.get(rowKey(focusOn.row))
    target?.focus({ preventScroll: focusOn.still })
  }, [focusOn])

  const nameOf = (row: RowRef, within: readonly EditItem[]) =>
    row.kind === 'library'
      ? (names.get(row.id) ?? String(row.id))
      : (groupsOf(within).find((group) => group.key === row.key)?.name ?? '')

  const save = (next: EditItem[]) => {
    setRefusal(undefined)
    commit(next, items)
  }

  const refuse = (words: string) => {
    refusals.current += 1
    setRefusal({ words, over: status, n: refusals.current })
  }

  /** The refusal shown, if one is: a status since said takes its place. */
  const refused = refusal?.over === status ? refusal : undefined

  // Focus leaving the section takes a refusal away, as Account's own forms
  // do: a long one would lie over what is focused next. One the leaving
  // itself has just raised stays, the same words again or not, since nothing
  // else says why the name went back.
  const onLeave = (event: FocusEvent<HTMLElement>) => {
    if (
      refused !== undefined &&
      focusLeaves(event, event.currentTarget.parentElement)
    )
      setRefusal((latest) => (latest === refusal ? undefined : latest))
  }

  const putBack = (current: Lift, within: readonly EditItem[]) => {
    setLift(undefined)
    setSaid(
      `${nameOf(current.row, within)} put back, ${describePlace(within, current.row, names)}.`,
    )
  }

  const drop = (row: RowRef, dropped: EditItem[]) => {
    setLift(undefined)
    setSaid(
      `${nameOf(row, dropped)} dropped, ${describePlace(dropped, row, names)}.`,
    )
    if (shapeOf(dropped) !== shapeOf(items)) save(dropped)
  }

  // The arrangement drawn under a lifted row was replaced, by a conflict, a
  // failure or a newer read: the lift ends, with the row where that puts it
  // or gone. An answer that only gives new groups their ids leaves it lifted.
  if (lift !== undefined && lift.from !== items) {
    const { row, from, carried } = lift
    const still = carried !== undefined
    if (shapeOf(from) === shapeOf(items)) setLift({ ...lift, from: items })
    else if (holds(items, row)) {
      putBack(lift, items)
      setFocusOn({ row, still })
    } else {
      setLift(undefined)
      setSaid(
        `${nameOf(row, from)} let go: it is no longer in the arrangement.`,
      )
      setFocusOn({ row: standIn(from, row, items), still })
    }
  }

  const shown = lift?.items ?? items
  const onHandlePress = useRowDrag({
    items: shown,
    carrying: lift?.carried !== undefined,
    list: () => list.current,
    drawn: (row) => handles.current.get(rowKey(row))?.closest('li'),
    onTake: (row) => {
      if (lift !== undefined && !sameRow(lift.row, row)) putBack(lift, items)
    },
    onCarry: (row, carried) =>
      setLift({ row, from: items, items: shown, carried }),
    onDrop: (row, place) => {
      drop(row, moveTo(shown, row, place))
      setFocusOn({ row, still: true })
    },
    onPutBack: () => {
      if (lift !== undefined) putBack(lift, items)
    },
  })

  /** Lifts `row` from the items drawn now, or drops it where it is lifted. */
  const liftOrDrop = (row: RowRef) => {
    const { lift: current, items: within } = now.current
    if (current !== undefined && sameRow(current.row, row)) {
      drop(row, current.items)
      return
    }
    setLift({ row, from: within, items: within })
    setSaid(
      `${nameOf(row, within)} lifted, ${describePlace(within, row, names)}. ${LIFTED}`,
    )
  }

  // Some screen readers press a button by a click alone: it does as Space
  // does. A pointer's click, which counts its presses in `detail`, follows
  // the press that was its drag, and the keys make none, taken as they go
  // down.
  const onHandleClick =
    (row: RowRef) => (event: MouseEvent<HTMLButtonElement>) => {
      const own = pressed.current && event.detail > 0
      pressed.current = false
      if (own || lift?.carried !== undefined) return
      const handle = event.currentTarget
      // Such a click moves no focus, so what leaving the old focus sets off
      // comes here, and is drawn before the row is lifted from it.
      flushSync(() => {
        if (lift !== undefined && !sameRow(lift.row, row)) putBack(lift, items)
        handle.focus()
      })
      liftOrDrop(row)
    }

  const onHandleKey =
    (row: RowRef) => (event: KeyboardEvent<HTMLButtonElement>) => {
      const current =
        lift !== undefined && sameRow(lift.row, row) ? lift : undefined
      // In a pointer's hand, a row is the pointer's to move and to drop: the
      // keys that would are kept from it, and from the page.
      if (current?.carried !== undefined && event.key !== 'Escape') {
        if (event.key !== 'Tab') event.preventDefault()
        return
      }
      if (event.key === ' ' || event.key === 'Enter') {
        event.preventDefault()
        if (!event.repeat) liftOrDrop(row)
        return
      }
      if (current === undefined) return
      if (event.key === 'Escape') {
        event.preventDefault()
        putBack(current, items)
        setFocusOn({ row })
        return
      }
      const by =
        event.key === 'ArrowUp' ? -1 : event.key === 'ArrowDown' ? 1 : undefined
      if (by === undefined) return
      // While lifted the arrows are the row's, not the page's to scroll.
      event.preventDefault()
      const next = step(current.items, row, by)
      if (next === undefined) return
      setLift({ ...current, items: next })
      setSaid(`${nameOf(row, next)}, ${describePlace(next, row, names)}`)
      setFocusOn({ row })
    }

  // Focus gone from a lifted row's handle puts the row back. Checked once
  // the render that may draw the row anew has run: its handle is then a new
  // element, which the effect above has focused.
  const onHandleBlur = (row: RowRef) => () => {
    if (now.current.lift === undefined) return
    queueMicrotask(() => {
      const { lift: current, items: within } = now.current
      if (current === undefined || !sameRow(current.row, row)) return
      if (document.activeElement === handles.current.get(rowKey(row))) return
      putBack(current, within)
    })
  }

  const remove = (group: EditGroup) => {
    const at = items.findIndex(
      (item) => item.kind === 'group' && item.key === group.key,
    )
    const next = withoutGroup(items, group.key)
    // Focus goes to what now stands where the group stood.
    const there = next[at] ?? next[at - 1]
    save(next)
    setFocusOn({ row: there === undefined ? undefined : refOf(there) })
  }

  const add = (event: FormEvent<HTMLFormElement>) => {
    event.preventDefault()
    const others = groupsOf(items).map((group) => group.name)
    const named = groupNameRefusal(newName, others)
    if (named !== undefined) {
      refuse(named)
      return
    }
    made.current += 1
    const next = withNewGroup(items, trimName(newName), `new${made.current}`)
    const over = saveRefusal(toSave(next))
    if (over !== undefined) {
      refuse(over)
      return
    }
    setNewName('')
    save(next)
  }

  const carried = lift?.carried
  /** What `row` is drawn with: its `base`, whether it is lifted, and where. */
  const look = (row: RowRef, base: string) => {
    if (lift === undefined || !sameRow(lift.row, row))
      return { className: base }
    if (carried === undefined)
      return { className: `${base} arrangement-lifted` }
    return {
      className: `${base} arrangement-lifted arrangement-dragged`,
      style: { ...carried.box, transform: `translateY(${carried.by}px)` },
    }
  }
  /** `rows`, a list's, with the room the carried row has in it, if any. */
  const inList = (rows: ReactElement[], group?: string) =>
    lift === undefined || carried === undefined || carried.place.group !== group
      ? rows
      : withRoom(
          rows,
          rowKey(lift.row),
          carried.place.index,
          carried.box.height,
        )

  // A group's handle runs down the side of its box (`admin.css`), so it reads
  // as moving the whole group and its libraries' handles stand inside it. Its
  // grip is drawn by the group's line, level with the name.
  const handleOf = (row: RowRef, name: string) => (
    <button
      type="button"
      className={
        row.kind === 'group'
          ? 'arrangement-handle arrangement-group-handle'
          : 'arrangement-handle'
      }
      aria-label={`Move ${name}`}
      ref={(button) => {
        const key = rowKey(row)
        if (button !== null) handles.current.set(key, button)
        return () => {
          if (handles.current.get(key) === button) handles.current.delete(key)
        }
      }}
      onPointerDown={(event) => {
        pressed.current = true
        onHandlePress(row)(event)
      }}
      onClick={onHandleClick(row)}
      onKeyDown={onHandleKey(row)}
      onBlur={onHandleBlur(row)}
    >
      {row.kind === 'library' && <span aria-hidden="true">⠿</span>}
    </button>
  )

  const libraryRow = (id: number) => {
    const row: RowRef = { kind: 'library', id }
    const name = nameOf(row, shown)
    return (
      <li key={rowKey(row)} {...look(row, 'arrangement-row')}>
        {handleOf(row, name)}
        <span className="arrangement-library">{name}</span>
      </li>
    )
  }

  const groupRow = (group: EditGroup) => {
    const row: RowRef = { kind: 'group', key: group.key }
    const others = groupsOf(items)
      .filter((other) => other.key !== group.key)
      .map((other) => other.name)
    return (
      <li key={rowKey(row)} {...look(row, 'arrangement-group')}>
        {handleOf(row, group.name)}
        <div className="arrangement-row">
          <GroupName
            name={group.name}
            others={others}
            held={hydrating}
            onRename={(name) => save(renamed(items, group.key, name))}
            onRefuse={refuse}
          />
          <button
            type="button"
            aria-label={`Delete ${group.name}`}
            onClick={() => remove(group)}
          >
            Delete
          </button>
        </div>
        <ol className="arrangement-members">
          {inList(group.libraries.map(libraryRow), group.key)}
        </ol>
      </li>
    )
  }

  return (
    <>
      <ol className="arrangement" ref={list} onBlur={onLeave}>
        {inList(
          shown.map((item) =>
            item.kind === 'group' ? groupRow(item) : libraryRow(item.id),
          ),
        )}
      </ol>
      <form className="settings-group" onSubmit={add} onBlur={onLeave}>
        <Row label="New group name">
          {(ids) => (
            <>
              <input
                id={ids.control}
                ref={newBox}
                aria-label="New group name"
                autoComplete="off"
                readOnly={hydrating}
                value={newName}
                onChange={(event) => setNewName(event.currentTarget.value)}
              />
              <button type="submit" disabled={hydrating}>
                New group
              </button>
            </>
          )}
        </Row>
      </form>
      <div className="arrangement-status">
        {/* A refusal is a new element each time, so that one in the words
            already here is still a change to the line: a live region has
            nothing to say where its text is as it was. The line itself
            stays, since a region has to be there before what it says. */}
        <p role="status">
          {refused === undefined ? (
            statusWords(status)
          ) : (
            <span key={refused.n}>{refused.words}</span>
          )}
        </p>
        {/* Unseen words rather than a height: they wrap where the message
            does, so the room is right at every width. */}
        <span className="arrangement-status-room" aria-hidden="true">
          {CHANGED_ELSEWHERE}
        </span>
      </div>
      <span className="visually-hidden" aria-live="polite">
        {said}
      </span>
    </>
  )
}

/**
 * A group's name, in a box drawn as the sidebar draws a group's heading,
 * its rule running on to Delete: saved on Enter or as the box is left,
 * where it changed and the name is one the server takes, and put back on
 * Escape. A refused name is said, and left in the box on Enter so it can be
 * mended; left behind, the box shows the stored name again. The box is as
 * wide as its words, so that the rule starts where they end.
 */
function GroupName({
  name,
  others,
  held,
  onRename,
  onRefuse,
}: {
  name: string
  others: readonly string[]
  /** Takes no typing yet. */
  held: boolean
  onRename: (name: string) => void
  onRefuse: (words: string) => void
}) {
  const [draft, setDraft] = useState<string>()
  const settle = (leaving: boolean) => {
    if (draft === undefined) return
    const trimmed = trimName(draft)
    if (trimmed === name) {
      setDraft(undefined)
      return
    }
    const refusal = groupNameRefusal(draft, others)
    if (refusal !== undefined) {
      onRefuse(refusal)
      if (leaving) setDraft(undefined)
      return
    }
    setDraft(undefined)
    onRename(trimmed)
  }
  return (
    <span className="arrangement-heading">
      <span className="arrangement-name-box">
        <span className="arrangement-name-room" aria-hidden="true">
          {draft ?? name}
        </span>
        <input
          className="arrangement-name"
          aria-label={`Rename ${name}`}
          autoComplete="off"
          spellCheck={false}
          readOnly={held}
          value={draft ?? name}
          onChange={(event) => setDraft(event.currentTarget.value)}
          onKeyDown={(event) => {
            // An Enter or an Escape that ends an input method's composition is
            // that method's. Safari sends it once the composition has ended,
            // marked only by keyCode 229.
            const { isComposing, keyCode } = event.nativeEvent
            if (isComposing || keyCode === 229) return
            if (event.key === 'Enter') {
              event.preventDefault()
              settle(false)
            } else if (event.key === 'Escape' && draft !== undefined) {
              event.preventDefault()
              setDraft(undefined)
            }
          }}
          onBlur={() => settle(true)}
        />
      </span>
    </span>
  )
}
