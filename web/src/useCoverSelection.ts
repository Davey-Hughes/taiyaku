import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
} from 'react'
import { OPENING_SAVE_WAIT_MS, progressSavedWithin } from './api'
import {
  type CoverKey,
  type CoverList,
  type MarkAction,
  type Selection,
  toggle,
} from './coverSelection'
import { markCovers, type Narrow } from './library'
import { sentenceOf } from './message'
import { invalidateLibraryViews } from './pageReads'
import { useOnReveal } from './pageSlot'
import type { PanelState } from './volumePanel'

export interface CoverSelection {
  active: boolean
  entering: boolean
  /**
   * Select mode as the page draws it: entered, or entering while an open
   * panel saves. The Select button's pressed state and every cover's link
   * read this one flag, so no frame shows Select pressed over a cover that
   * opens.
   */
  on: boolean
  pending: boolean
  error: string | undefined
  keys: ReadonlySet<CoverKey>
  start: () => void
  cancel: () => void
  toggle: (
    list: CoverList,
    order: readonly CoverKey[],
    key: CoverKey,
    shift: boolean,
  ) => void
  submit: (action: MarkAction) => Promise<void>
}

interface Session {
  generation: symbol
  selection?: Selection
  entering?: boolean
  pending?: boolean
  error?: string
}

const empty: Selection = { keys: new Set() }
const idle = (): Session => ({ generation: Symbol() })

type SelectionEntry = CoverSelection & {
  enterAfterClosing: (panels: readonly PanelState[], after: () => void) => void
}

export function useCoverSelection(
  scope: string,
  narrow: Narrow | undefined,
  visible?: ReadonlySet<CoverKey>,
): SelectionEntry {
  const [session, setSession] = useState(idle)
  const [at, setAt] = useState(scope)
  const {
    generation,
    selection,
    entering = false,
    pending = false,
    error,
  } = session
  if (at !== scope) {
    setAt(scope)
    setSession(idle())
  } else if (visible && selection) {
    // A refresh can move a work out of Continue or the current filter.
    const kept = new Set([...selection.keys].filter((key) => visible.has(key)))
    const anchor = selection.anchor
    const keptAnchor = anchor && visible.has(anchor.key) ? anchor : undefined
    if (kept.size !== selection.keys.size || keptAnchor !== anchor) {
      setSession({ ...session, selection: { anchor: keptAnchor, keys: kept } })
    }
  }
  useOnReveal(() => setSession(idle()))

  // A delayed panel close can enter only the still-visible visit that asked.
  const drawn = useRef<symbol>(undefined)
  const entry = useRef<AbortController>(undefined)
  useLayoutEffect(() => {
    drawn.current = generation
    return () => {
      drawn.current = undefined
      entry.current?.abort()
    }
  }, [generation])

  const active = selection !== undefined
  useLayoutEffect(() => {
    if (active) entry.current?.abort()
  }, [active])

  const keys = selection?.keys ?? empty.keys
  const out = useRef<symbol>(undefined)
  const cancel = useCallback(() => {
    entry.current?.abort()
    setSession(idle())
  }, [])
  useEffect(() => {
    if (!active && !entering) return
    const onKey = (event: KeyboardEvent) => {
      if (
        event.key !== 'Escape' ||
        event.defaultPrevented ||
        event.isComposing ||
        event.keyCode === 229
      )
        return
      event.preventDefault()
      cancel()
    }
    window.addEventListener('keydown', onKey)
    return () => window.removeEventListener('keydown', onKey)
  }, [active, entering, cancel])

  const change = (next: (prev: Selection) => Selection | undefined) => {
    if (drawn.current !== generation || out.current === generation) return
    setSession((prev) => {
      if (prev.generation !== generation || prev.pending) return prev
      const selection = next(prev.selection ?? empty)
      return selection === undefined ? idle() : { generation, selection }
    })
  }

  return {
    active,
    entering,
    on: active || entering,
    pending,
    error,
    keys,
    start: () => change((prev) => prev),
    cancel,
    toggle: (list, order, key, shift) =>
      change((prev) => {
        const next = toggle(prev, list, order, key, shift)
        return next.keys.size === 0 ? undefined : next
      }),
    enterAfterClosing: (panels, after) => {
      if (
        drawn.current !== generation ||
        entry.current?.signal.aborted === false
      )
        return
      const attempt = new AbortController()
      entry.current = attempt
      setSession((prev) =>
        prev.generation === generation ? { ...prev, entering: true } : prev,
      )
      const refused = () => {
        if (attempt.signal.aborted) return
        attempt.abort()
        setSession((prev) =>
          prev.generation === generation ? { ...prev, entering: false } : prev,
        )
      }
      let left = panels.length
      for (const panel of panels) {
        panel.closeForSelection(
          attempt.signal,
          () => {
            if (--left === 0 && !attempt.signal.aborted) after()
          },
          refused,
        )
      }
    },
    submit: async (action) => {
      if (
        keys.size === 0 ||
        pending ||
        out.current === generation ||
        drawn.current !== generation
      )
        return
      out.current = generation
      setSession((prev) =>
        prev.generation === generation
          ? { ...prev, pending: true, error: undefined }
          : prev,
      )
      try {
        await progressSavedWithin(OPENING_SAVE_WAIT_MS)
        await markCovers(action, keys, narrow)
      } catch (err) {
        setSession((prev) =>
          prev.generation === generation
            ? { ...prev, pending: false, error: sentenceOf(err) }
            : prev,
        )
        return
      } finally {
        if (out.current === generation) out.current = undefined
      }
      setSession((prev) => (prev.generation === generation ? idle() : prev))
      // The POST committed even if a refresh fails, or the reader moved on.
      await invalidateLibraryViews().catch(() => undefined)
    },
  }
}

/** Enter only after every open panel has closed through its editor's save. */
export function afterClosingPanels(
  selection: SelectionEntry,
  ...panels: readonly [PanelState, ...PanelState[]]
): CoverSelection {
  if (selection.active) return selection
  return {
    ...selection,
    start: () => selection.enterAfterClosing(panels, selection.start),
    toggle: (...args) =>
      selection.enterAfterClosing(panels, () => selection.toggle(...args)),
  }
}
