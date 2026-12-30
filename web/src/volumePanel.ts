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
  type RefCallback,
  type RefObject,
  useCallback,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
} from 'react'
import {
  type AlignmentCard,
  type EditionCard,
  work as fetchWork,
  type WorkDetail,
} from './library'
import { landFocus } from './landFocus'
import { messageOf } from './message'
import type { TitleFlush } from './MetadataEditor'
import { useOnReveal, useReveals } from './pageSlot'

/**
 * What a volume's panel draws from `/api/library/works/{slug}`, or why it
 * could not be read.
 */
interface KnownDetail {
  alignments: AlignmentCard[]
  editions: EditionCard[]
  /** In no series: the panel calls it a book, and a volume otherwise. */
  book: boolean
  /** A comic issue, which the panel calls an issue, in a series or in none. */
  issue?: boolean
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
    ...(w.issue === undefined ? {} : { issue: true }),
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
   * The element of `tile` that takes focus from the panel: on a close by
   * Escape, called as passed by the render that opened the panel, so what it
   * closes over is that render's; and once the open tile has gone from the
   * page, asked of the tiles left.
   */
  backTo: (tile: HTMLElement) => HTMLElement | null
  /**
   * Whether a panel the page no longer draws closes: its tile gone from the
   * list, and in the Continue row its card unreadable or the panel switched
   * off, where a grid's tile still draws one. Left open, it would come back
   * with nobody having asked, once the tile is drawn again (O417). Unset on the
   * series page, which keeps its panel through the table.
   */
  closesUndrawn?: boolean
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
  /** The open panel's own `ref`, which fills `box`. */
  boxRef: RefCallback<HTMLDivElement>
  editor: RefObject<TitleFlush | null>
  /** Opens `slug`'s panel and reads its detail once. */
  reveal: (slug: string) => void
  /** `i`'s press: opens, or closes and gives `button` focus back. */
  toggle: (slug: string, button: HTMLElement) => void
  /** Closes the open panel, after the editor's save; `after` runs once it has. */
  close: (after?: () => void) => void
  /** Closes through the editor and holds the panel closed until the entry ends. */
  closeForSelection: (
    signal: AbortSignal,
    closed: () => void,
    refused: () => void,
  ) => void
  /**
   * `close` for a tile that has left the screen's view, which `stay` drops
   * while it waits.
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
  follow,
  laidFor,
  backTo,
  closesUndrawn = false,
  page,
  drawn,
  onDetailChanged,
  coverWrites,
}: PanelScreen): PanelState {
  const ownCoverWrites = useCoverWrites()
  const [open, setOpen] = useState<string | undefined>()
  // Keyed by slug and kept for the life of the page, so a panel opened again
  // sends no request. A failure is cached too, as its own message — retrying
  // on every re-render would turn a 500 into a request loop.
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
  // would sail past it and fire again, as when `i` is pressed to open, close
  // and open the panel before the first answer lands. An entry for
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
   * The open volume's panel: its editor, its alignment detail and
   * ↓ Download.
   */
  const openPanel = useRef<HTMLDivElement>(null)
  /** The open volume's tile, which its panel is laid from. */
  const openTile = useRef<HTMLLIElement>(null)
  /** The open panel's editor, whose `flush` every close waits on. */
  const editor = useRef<TitleFlush>(null)
  /** The newest `choosePanel` call; one waiting on a save is then dropped. */
  const choosing = useRef<symbol>(undefined)
  /** The volume whose panel that call opens, while it waits on a save. */
  const waitingFor = useRef<string>(undefined)
  const selectionEntry = useRef<AbortSignal>(undefined)
  const enteringSelection = () => selectionEntry.current?.aborted === false
  /**
   * The volume whose panel is open as of the last change `choosePanel`
   * made, which `open` holds only from the next render.
   */
  const opened = useRef<string>(undefined)
  /** The `choosePanel` call `leave` made. */
  const leaving = useRef<symbol>(undefined)
  /** Where the open panel's tile was, once a draw took the panel with focus in it. */
  const lost = useRef<{
    list: Element | null
    at: number
    main: HTMLElement | null
  }>(undefined)
  // One function for the life of the hook: a new one would have React detach
  // and attach the ref at every draw. A ref is detached while its element is
  // still in the page, so the focus and the tile's place can still be read.
  const boxRef = useCallback((panel: HTMLDivElement) => {
    openPanel.current = panel
    return () => {
      openPanel.current = null
      // A close made here has already saved the title, and sent focus where it
      // belongs or left it to the press that made it.
      if (opened.current === undefined) return
      // Any other way out loses the editor with what is typed in it, and no
      // later close finds one to ask. Nobody waits on this save: the panel its
      // refusal would be shown in is gone.
      void editor.current?.flush()
      if (!panel.contains(document.activeElement)) return
      // The grid's tile holds its panel, and its own ref is detached first. A
      // Continue row that goes whole has detached its card's: no list is left.
      const tile = panel.closest('li') ?? openTile.current
      const list = tile?.parentElement ?? null
      lost.current = {
        list,
        at: tile && list ? [...list.children].indexOf(tile) : 0,
        main: panel.closest('main'),
      }
    }
  }, [])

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
  // waiting on the editor's save still follows. `leaving` is left: `stay`
  // counts it only while it is `choosing`, cleared here, and every later call
  // is a new symbol.
  // biome-ignore lint/correctness/useExhaustiveDependencies: `arrivals` is the trigger; the body writes only refs.
  useLayoutEffect(() => {
    opened.current = undefined
    choosing.current = undefined
    waitingFor.current = undefined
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

  // A read, after a mark in the panel or after anything else, can take the
  // open panel's tile away, or leave it unable to draw the panel. Focus in the
  // panel would be dropped with it, and the next Tab would start again at the
  // top of the page: it goes to the first tile that can take it from that
  // place on, else to the nearest before, else to `main`. Nothing scrolls, as
  // nobody moved.
  const reveals = useReveals()
  const shownAt = useRef({ page, reveals })
  useLayoutEffect(() => {
    const gone = lost.current
    const was = shownAt.current
    lost.current = undefined
    shownAt.current = { page, reveals }
    if (openPanel.current !== null) return
    // Read before focus moves: the gone panel's listeners are still on, take
    // the move for focus leaving it, and drop the call that waits.
    const next = waitingFor.current
    // A page moved to or shown again closes its panel as it arrives, and is
    // not entered at a tile. A hidden page detaches its refs too. Something
    // else drawn at the same time may have taken focus.
    const at = document.activeElement
    if (
      gone !== undefined &&
      was.page === page &&
      was.reveals === reveals &&
      (at === null || at === document.body)
    ) {
      const stops = gone.list?.isConnected
        ? [...gone.list.children].map((tile) => backTo(tile as HTMLElement))
        : []
      const target =
        stops.slice(gone.at).find((stop) => stop !== null) ??
        stops
          .slice(0, gone.at)
          .reverse()
          .find((stop) => stop !== null)
      if (target) target.focus({ preventScroll: true })
      else if (gone.main !== null) landFocus(gone.main)
    }
    // Another volume's panel asked for, and waiting on the save of the one
    // gone, opens now: with the editor gone nothing is left to wait for.
    if (closesUndrawn && open !== undefined) choosePanel(next)
  })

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
   * `after` runs once the change is made. The open volume asked for again
   * (`stay`) is no change, so it sends nothing. Answers the call.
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
      waitingFor.current = answer === null ? undefined : next
      if (answer === null) {
        opened.current = next
        setOpen(next)
        after?.()
        return
      }
      void answer.then((stored) => {
        const newest = choosing.current === call
        if (stored && newest) {
          ask()
          return
        }
        if (newest) waitingFor.current = undefined
        entry?.refused()
      })
    }
    ask()
    return call
  }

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
      target?.focus(options)
    }
  }

  // The open panel's closes, as `usePopover`'s are: an Escape, caught on the
  // way down and stopped so that it closes nothing below it, unless it is the
  // Title field's own or ends a composition; a press outside the tile and its
  // panel, though not on the scrollbar of what scrolls the page, `main` or the
  // document's root, which may be the way to ↓ Download; and focus arriving
  // outside.
  // biome-ignore lint/correctness/useExhaustiveDependencies: The handlers read only refs and `setOpen`, so those from the render that opened the panel serve until it closes.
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
    document.addEventListener('focusin', onFocus)
    return () => {
      document.removeEventListener('keydown', onKey, true)
      document.removeEventListener('pointerdown', onPress)
      document.removeEventListener('focusin', onFocus)
    }
  }, [open])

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

  // **Toggle lives here, not inside `reveal`**, which stays a plain "make this
  // the open one". The per-slug `detail` cache and `pending` guard are
  // untouched either way, so closing loses nothing fetched and reopening never
  // refetches.
  const toggle = (slug: string, button: HTMLElement) => {
    if (open === slug) {
      // A click need not focus the button, and focus in the panel would go with
      // it.
      choosePanel(undefined, refocus(button))
    } else {
      reveal(slug)
    }
  }

  return {
    open,
    detail,
    tile: openTile,
    box: openPanel,
    boxRef,
    editor,
    reveal,
    toggle,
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
      // Only `leave`'s own close: an Escape or a press outside made since
      // still closes the panel.
      if (
        slug !== undefined &&
        leaving.current !== undefined &&
        leaving.current === choosing.current
      ) {
        choosePanel(slug)
      }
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
