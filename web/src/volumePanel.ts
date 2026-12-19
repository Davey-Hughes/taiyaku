/**
 * The state of a volume's `i` panel (O283): which volume's is open, each
 * volume's detail once read, and every open and close. Apart from `Series`
 * so that the Library home's Continue row can draw the panel too (O417). A
 * screen may draw the panel outside its tile, so "inside" asks of the open
 * tile and the open panel both. Each screen keeps its tiles' markup and how
 * its panel is laid. `VolumePanel.tsx` draws the panel, from a file of its
 * own because `useComponentExportOnlyModules` refuses a hook and a component
 * in one, as `gate.ts` says.
 */
import {
  type RefObject,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
} from 'react'
import type { BrowsePrefs } from './browseModule'
import {
  type AlignmentCard,
  type EditionCard,
  work as fetchWork,
  type WorkDetail,
} from './library'
import { messageOf } from './message'
import type { TitleFlush } from './MetadataEditor'
import { useOnReveal } from './pageSlot'

/**
 * What a volume's panel draws from `/api/library/works/{slug}`, or why it
 * could not be read.
 */
interface KnownDetail {
  alignments: AlignmentCard[]
  editions: EditionCard[]
  /** In no series: the panel calls it a book, and a volume otherwise. */
  book: boolean
  /** Whether this work holds a custom cover; sent to an administrator alone. */
  custom_cover?: boolean
  /** Whether `/works/:slug` curation is available for this caller. */
  curation?: boolean
}

export type Detail = KnownDetail | { error: string }

export interface CoverFlags {
  work?: boolean
  editions: ReadonlyMap<string, boolean | undefined>
}

type CoverChange = { edition: string | undefined; customCover: boolean }
type CoverAction = 'upload' | 'reset'

export interface CoverWrites {
  busy: ReadonlyMap<string, CoverAction>
  begin: (slug: string, action: CoverAction) => (() => void) | undefined
}

/** One write per work on the page, even while its editor unmounts. */
export function useCoverWrites(): CoverWrites {
  const pending = useRef(new Map<string, CoverAction>())
  const [busy, setBusy] = useState<ReadonlyMap<string, CoverAction>>(
    () => new Map(),
  )
  const publish = () => setBusy(new Map(pending.current))
  return {
    busy,
    begin: (slug, action) => {
      // Two actions can arrive before the disabled controls are rendered.
      if (pending.current.has(slug)) return undefined
      pending.current.set(slug, action)
      publish()
      return () => {
        pending.current.delete(slug)
        publish()
      }
    },
  }
}

/** The parts of work `w` its panel draws. */
function detailOf(w: WorkDetail): KnownDetail {
  return {
    alignments: w.alignments,
    editions: w.editions,
    book: w.series === null,
    ...(w.custom_cover === undefined ? {} : { custom_cover: w.custom_cover }),
    ...(w.curation === true ? { curation: true } : {}),
  }
}

/** `record` without `key`. */
function without<T>(record: Record<string, T>, key: string): Record<string, T> {
  const { [key]: _gone, ...rest } = record
  return rest
}

/**
 * Whether a press at `event`'s point lands on `scroller`'s scrollbar: past the
 * right or the foot of the box it shows its content in, while it overflows that
 * way, where a classic scrollbar is drawn; the strip `scrollbar-gutter: stable`
 * (`library.css`) keeps where nothing scrolls is blank space. A press on either
 * reaches the page as one on the scroller, so only the point tells them apart.
 * The root's own box scrolls with the document, so the window's is read for it.
 */
function onScrollbarOf(
  scroller: Element,
  { clientX, clientY }: PointerEvent,
): boolean {
  const right = scroller.scrollHeight > scroller.clientHeight
  const foot = scroller.scrollWidth > scroller.clientWidth
  if (scroller === document.documentElement) {
    return (
      (right && clientX >= scroller.clientWidth) ||
      (foot && clientY >= scroller.clientHeight)
    )
  }
  const box = scroller.getBoundingClientRect()
  return (
    (right &&
      clientX >= box.left + scroller.clientLeft + scroller.clientWidth) ||
    (foot && clientY >= box.top + scroller.clientTop + scroller.clientHeight)
  )
}

/** What a screen hands the panel it draws under its tiles. */
export interface PanelScreen {
  /** The browse `panel` preference. */
  mode: BrowsePrefs['panel']
  /**
   * Lays the open panel from its tile, now and while it stays open; answers
   * what stops that. Called as passed by the render that opened the panel
   * or changed `laidFor`, so what it closes over is that render's.
   */
  follow: (panel: HTMLElement, tile: HTMLElement) => (() => void) | undefined
  /** A value whose change lays the panel again (Series: `layout`). */
  laidFor?: unknown
  /**
   * The series or library the address names. A move to another reuses the
   * screen and is leaving the page all the same, so the open panel goes with it.
   */
  page: unknown
  /**
   * The element of `tile` a close by Escape gives focus back to. Called as
   * passed by the render that opened the panel or changed the mode, so what
   * it closes over is that render's.
   */
  backTo: (tile: HTMLElement) => HTMLElement | null
  /**
   * Which list of tiles the panel is drawn in, where the page draws its
   * tiles anew while it stays (Library's grid and its search hits): a change
   * closes the open panel, as a list drawn anew opens none.
   */
  drawn?: unknown
  /**
   * Hears that an edit changed `slug`'s detail: another hook's `forget`,
   * where two screens on one page each read a
   * work's detail of their own (Library's Continue row and its grid).
   */
  onDetailChanged?: (slug: string, cover?: CoverChange) => void
  coverWrites?: CoverWrites
}

/** What `useVolumePanel(screen)` answers. */
export interface PanelState {
  /** The slug whose panel is open. */
  open: string | undefined
  /** Each volume's detail once read, by slug. */
  detail: Readonly<Record<string, Detail>>
  /** Refs for the open tile, the open panel and its editor. */
  tile: RefObject<HTMLLIElement | null>
  box: RefObject<HTMLDivElement | null>
  editor: RefObject<TitleFlush | null>
  /** Opens `slug`'s panel and reads its detail once. */
  reveal: (slug: string) => void
  /** `i`'s press: opens, or closes and gives `button` focus back. */
  toggle: (slug: string, button: HTMLElement) => void
  /** `on-select`'s pointer and focus arriving on a tile, each with its guard. */
  pointed: (slug: string) => void
  focused: (slug: string) => void
  /** Closes the open panel, after the editor's save; `after` runs once it has. */
  close: (after?: () => void) => void
  /** Closes through the editor and holds the panel closed until the entry ends. */
  closeForSelection: (
    signal: AbortSignal,
    closed: () => void,
    refused: () => void,
  ) => void
  /**
   * `close` for a tile that has left the screen's view: its own focus and
   * pointer coming back into it or its panel leave the close waiting.
   */
  leave: (after?: () => void) => void
  /** Drops a `leave` still waiting: its tile is back in the screen's view. */
  stay: () => void
  /**
   * A close's `after` that gives `target` focus unless the person moved it,
   * focused with `options`.
   */
  refocus: (target: HTMLElement | null, options?: FocusOptions) => () => void
  /**
   * Drops `slug`'s detail after an edit in another panel:
   * its panel open now reads it again, and one opened later reads it anew.
   */
  forget: (slug: string, cover?: CoverChange) => void
  /**
   * Last confirmed values by slug, independent of the open panel and of the
   * edition list a tile or a successful detail read supplies.
   */
  coverFlags: Record<string, CoverFlags>
  coverWrites: CoverWrites
  /** Records a confirmed cover edit and refreshes this panel and any sibling. */
  coverChanged: (
    slug: string,
    edition: string | undefined,
    customCover: boolean,
  ) => void
}

/**
 * The state of the panel a screen draws under its tiles: which volume's is
 * open, each volume's detail once read, and every open and close, each once
 * the open editor has saved.
 */
export function useVolumePanel({
  mode,
  follow,
  laidFor,
  backTo,
  page,
  drawn,
  onDetailChanged,
  coverWrites,
}: PanelScreen): PanelState {
  const ownCoverWrites = useCoverWrites()
  const [open, setOpen] = useState<string | undefined>()
  // Keyed by slug and kept for the life of the page. **The cache is what makes
  // `on-select` affordable**: the panel then follows the pointer and the focus
  // ring, and without this that is one request per volume per hover. A failure
  // is cached too, as its own message — retrying on every re-render would turn
  // a 500 into a request loop.
  const [detail, setDetail] = useState<Record<string, Detail>>({})
  // Keep flags through close and failed reads, independently of edition
  // membership. Only an accepted successful read replaces them.
  const [coverFlags, setCoverFlags] = useState<Record<string, CoverFlags>>({})
  // Callers check the request order before handing us a result, so an
  // overtaken success cannot overwrite a confirmed edit.
  const receiveDetail = (slug: string, next: Detail) => {
    setDetail((prev) => ({ ...prev, [slug]: next }))
    if ('error' in next) return
    setCoverFlags((prev) => ({
      ...prev,
      [slug]: {
        work: next.custom_cover,
        editions: new Map(
          next.editions.map((edition) => [edition.key, edition.custom_cover]),
        ),
      },
    }))
  }
  // `detail[slug] !== undefined` only tells us a request has *settled* — a
  // second `reveal()` for the same slug while the first is still in flight
  // would sail past it and fire again. That is not hypothetical: in
  // `on-select` mode a tile carries both `onMouseEnter` and
  // `onFocusCapture`, and a real click moves focus to the link before the
  // click fires, so hovering a tile and then clicking it routes through
  // both handlers before the first request can have returned. An entry for
  // each slug in flight, made *before* the fetch is issued, closes that gap;
  // a `ref` rather than `useState` so marking it is synchronous
  // and never itself schedules a render. It must not double as a loading
  // sentinel in `detail` — the "Reading…" state is `detail[slug] ===
  // undefined`, and seeding that with a placeholder would change what the
  // panel shows while the real request is still outstanding.
  const pending = useRef<Map<string, () => boolean>>(new Map())
  /**
   * The number of the newest detail read sent for each volume, by slug. A
   * read is drawn only while it is its volume's newest: an older one landing
   * after a newer one would draw over it what the newer read replaced.
   */
  const newestRead = useRef<Record<string, number>>({})
  /** Numbers a read of `slug` sent now; whether it is still the newest. */
  const sendRead = (slug: string) => {
    const mine = (newestRead.current[slug] ?? 0) + 1
    newestRead.current[slug] = mine
    return () => newestRead.current[slug] === mine
  }
  /**
   * The open volume's panel: its editor, its alignment detail and, in
   * `button` mode, ↓ Download.
   */
  const openPanel = useRef<HTMLDivElement>(null)
  /** The open volume's tile, which its panel is laid from. */
  const openTile = useRef<HTMLLIElement>(null)
  /** The open panel's editor, whose `flush` every close waits on. */
  const editor = useRef<TitleFlush>(null)
  /** The newest `choosePanel` call; one waiting on a save is then dropped. */
  const choosing = useRef<symbol>(undefined)
  const selectionEntry = useRef<AbortSignal>(undefined)
  const enteringSelection = () => selectionEntry.current?.aborted === false
  /**
   * The volume whose panel is open as of the last change `choosePanel`
   * made, which `open` holds only from the next render.
   */
  const opened = useRef<string>(undefined)
  /**
   * True only while a close sends focus back to its tile: in `on-select`
   * mode that focus would otherwise reveal the panel again.
   */
  const refocusing = useRef(false)
  /** The `choosePanel` call `leave` made. */
  const leaving = useRef<symbol>(undefined)

  // A page shown again from under a reader, or rendered for another series or
  // library, arrives with no panel open, and a change waiting on the
  // editor's save is dropped with it: a panel left open would be drawn again
  // over the page come back to.
  const [arrivals, setArrivals] = useState(0)
  const arrive = () => {
    setOpen(undefined)
    setArrivals((n) => n + 1)
  }
  // The refs go as the arrival commits, not in its render: a render dropped
  // before it commits leaves the page drawn with its panel, which a change
  // waiting on the editor's save still follows. `leaving` is left: `held`
  // counts it only while it is `choosing`, cleared here, and every later call
  // is a new symbol.
  // biome-ignore lint/correctness/useExhaustiveDependencies: `arrivals` is the trigger; the body writes only refs.
  useLayoutEffect(() => {
    opened.current = undefined
    choosing.current = undefined
  }, [arrivals])
  useOnReveal(arrive)

  // A move drops the open panel in the render that draws the page moved to.
  const [arrivedAt, setArrivedAt] = useState(page)
  if (arrivedAt !== page) {
    setArrivedAt(page)
    arrive()
  }

  // A list of tiles drawn anew, or drawn away, arrives with no panel open,
  // as a page does.
  const [drawnAt, setDrawnAt] = useState(drawn)
  if (drawnAt !== drawn) {
    setDrawnAt(drawn)
    arrive()
  }

  // The screen lays the open panel as it opens and while it stays open, and
  // again when `laidFor` changes.
  // biome-ignore lint/correctness/useExhaustiveDependencies: `open` and `laidFor` are triggers; the body reads the refs, and `follow` as the render that opened or laid the panel gave it.
  useLayoutEffect(() => {
    const panelBox = openPanel.current
    const tile = openTile.current
    if (panelBox === null || tile === null) return
    return follow(panelBox, tile)
  }, [open, laidFor])

  /**
   * Every change of which volume's panel is open: the open editor's `flush`
   * first, asked again after each `true` (text typed while a save was out),
   * then the change once it answers `null`; none on `false`, the failure or
   * the unwritten reason then shown in the panel still open. A call made
   * while one waits replaces it.
   * `after` runs once the change is made. The open volume asked for again is
   * no change, so its tile's focus and pointer send nothing. Answers the call.
   */
  const choosePanel = (
    next: string | undefined,
    after?: () => void,
    entry?: { signal: AbortSignal; refused: () => void },
  ): symbol => {
    const call = Symbol()
    if (!entry && enteringSelection()) return call
    choosing.current = call
    const ask = () => {
      if (entry?.signal.aborted) return
      const answer =
        next === opened.current ? null : (editor.current?.flush() ?? null)
      if (answer === null) {
        opened.current = next
        setOpen(next)
        after?.()
        return
      }
      void answer.then((stored) => {
        if (stored && choosing.current === call) ask()
        else entry?.refused()
      })
    }
    ask()
    return call
  }

  /** Whether `slug`'s panel is closing by `leave`, the close still waiting. */
  const held = (slug: string) =>
    leaving.current !== undefined &&
    leaving.current === choosing.current &&
    slug === opened.current

  /**
   * A close's `after` that focuses `target`, with `options`. Focus left in
   * the panel would be dropped with it, and the next Tab would start again
   * at the top of the page. Focus the person has moved elsewhere, while the
   * close waited on a save, stays where they put it.
   */
  const refocus = (target: HTMLElement | null, options?: FocusOptions) => {
    const from = document.activeElement
    return () => {
      const now = document.activeElement
      const dropped =
        now === document.body || openPanel.current?.contains(now) === true
      if (now !== from && !dropped) return
      refocusing.current = true
      try {
        target?.focus(options)
      } finally {
        refocusing.current = false
      }
    }
  }

  // The open panel's closes, as `usePopover`'s are: an Escape, caught on the
  // way down and stopped so that it closes nothing below it, unless it is the
  // Title field's own or ends a composition; a press outside the tile and its
  // panel, though not on the scrollbar of what scrolls the page, `main` or the
  // document's root, which may be the way to ↓ Download; and in `button` mode,
  // focus arriving outside. In `on-select` mode, focus on another tile moves
  // the panel instead.
  // biome-ignore lint/correctness/useExhaustiveDependencies: The handlers read only refs, `setOpen` and the mode, so those from the render that opened the panel serve until it closes or the mode changes.
  useEffect(() => {
    if (open === undefined) return
    const inside = (target: EventTarget | null) =>
      target instanceof Node &&
      ((openTile.current?.contains(target) ?? false) ||
        (openPanel.current?.contains(target) ?? false))
    const onKey = (event: KeyboardEvent) => {
      const tile = openTile.current
      if (event.key !== 'Escape' || tile === null) return
      if (event.isComposing || event.keyCode === 229) return
      const { target } = event
      if (
        target instanceof Element &&
        target.matches("textarea[name='title'][data-editing]")
      ) {
        return
      }
      event.stopPropagation()
      // A close already waiting for Select still owns the editor's save.
      choosePanel(undefined, refocus(backTo(tile)))
    }
    const onPress = (event: PointerEvent) => {
      const { target } = event
      if (inside(target)) return
      if (
        target instanceof Element &&
        (target === document.documentElement ||
          target.matches('.library > main')) &&
        onScrollbarOf(target, event)
      ) {
        return
      }
      choosePanel(undefined)
    }
    const onFocus = (event: FocusEvent) => {
      if (!inside(event.target)) choosePanel(undefined)
    }
    document.addEventListener('keydown', onKey, true)
    document.addEventListener('pointerdown', onPress)
    if (mode === 'button') document.addEventListener('focusin', onFocus)
    return () => {
      document.removeEventListener('keydown', onKey, true)
      document.removeEventListener('pointerdown', onPress)
      document.removeEventListener('focusin', onFocus)
    }
  }, [open, mode])

  /**
   * Sends a read of `slug`'s detail, drawn as it lands while it is the newest
   * sent.
   */
  const readDetail = (slug: string) => {
    const newest = sendRead(slug)
    pending.current.set(slug, newest)
    /** Clears the entry when it is still this read's; whether to draw it. */
    const landed = () => {
      if (pending.current.get(slug) === newest) pending.current.delete(slug)
      return newest()
    }
    fetchWork(slug)
      .then((w) => {
        if (landed()) receiveDetail(slug, detailOf(w))
      })
      .catch((err: unknown) => {
        if (landed()) receiveDetail(slug, { error: messageOf(err) })
      })
  }

  const reveal = (slug: string) => {
    if (enteringSelection()) return
    choosePanel(slug)
    // An entry is the check of its read: once a newer read has overtaken it,
    // that read draws nothing, so it holds back no read sent now.
    if (detail[slug] !== undefined || pending.current.get(slug)?.() === true) {
      return
    }
    readDetail(slug)
  }

  const forget: PanelState['forget'] = (slug, cover) => {
    if (cover !== undefined) {
      const { edition, customCover } = cover
      setCoverFlags((prev) => {
        const flags = prev[slug] ?? { editions: new Map<string, boolean>() }
        return {
          ...prev,
          [slug]:
            edition === undefined
              ? { ...flags, work: customCover }
              : {
                  ...flags,
                  editions: new Map(flags.editions).set(edition, customCover),
                },
        }
      })
    }
    if (opened.current === slug) {
      readDetail(slug)
      return
    }
    // A read still out was sent before the edit.
    newestRead.current[slug] = (newestRead.current[slug] ?? 0) + 1
    setDetail((prev) => without(prev, slug))
  }

  // **Toggle lives here, not inside `reveal`.** `reveal` is also what
  // `on-select`'s `pointed` and `focused` call, where pointing at a tile a
  // second time must still show it — toggling there would close the panel on
  // the second hover instead. The button is the one caller that means "open
  // *or* close this one", so this is the only place that decides between them;
  // `reveal` stays a plain "make this the open one" and the per-slug `detail`
  // cache and `pending` guard are untouched either way, so closing loses
  // nothing fetched and reopening never refetches.
  const toggle = (slug: string, button: HTMLElement) => {
    if (open === slug) {
      // A click need not focus the button, and focus in the panel would go with
      // it.
      choosePanel(undefined, refocus(button))
    } else {
      reveal(slug)
    }
  }

  const focused = (slug: string) => {
    if (!refocusing.current && !held(slug)) reveal(slug)
  }

  const pointed = (slug: string) => {
    // Not while focus is in the open panel: a pointer passing over other tiles,
    // the rows the panel lies over among them, would take the panel from the
    // person typing in it. Nor while its field holds a title whose save failed,
    // which the move would send again at every tile passed. Focus moving to
    // this tile is a choice, and still reveals it.
    if (
      openPanel.current?.contains(document.activeElement) ||
      editor.current?.failed() === true ||
      held(slug)
    ) {
      return
    }
    reveal(slug)
  }

  return {
    open,
    detail,
    tile: openTile,
    box: openPanel,
    editor,
    reveal,
    toggle,
    pointed,
    focused,
    close: (after) => {
      choosePanel(undefined, after)
    },
    closeForSelection: (signal, closed, refused) => {
      if (signal.aborted) return
      selectionEntry.current = signal
      choosePanel(undefined, closed, { signal, refused })
    },
    leave: (after) => {
      leaving.current = choosePanel(undefined, after)
    },
    stay: () => {
      const slug = opened.current
      if (slug !== undefined && held(slug)) choosePanel(slug)
    },
    refocus,
    forget,
    coverFlags,
    coverWrites: coverWrites ?? ownCoverWrites,
    coverChanged: (slug, edition, customCover) => {
      const cover = { edition, customCover }
      // Number the replacement read (or invalidate the pending read if the
      // panel closed) in both panels before any older request can draw again.
      forget(slug, cover)
      onDetailChanged?.(slug, cover)
    },
  }
}
