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
import { pickCopy, unpickCopy } from './copies'
import { useOnReveal } from './pageSlot'
import { landFocus } from './landFocus'
import {
  type AlignmentCard,
  type CopyCard,
  type CopySet,
  type EditionCard,
  type KeptApart,
  work as fetchWork,
  type WorkCard,
  type WorkDetail,
} from './library'
import type { TitleFlush } from './MetadataEditor'
import { messageOf, sentenceOf } from './message'
import { invalidateLibraryViews } from './pageReads'

/**
 * What a volume's panel draws from `/api/library/works/{slug}`, or why it
 * could not be read. `editions` are the work's own, which carry the content
 * match marks an administrator is sent; the series' cards carry none.
 */
interface KnownDetail {
  alignments: AlignmentCard[]
  editions: EditionCard[]
  kept_apart: KeptApart[]
  /** In no series: the panel calls it a book, and a volume otherwise. */
  book: boolean
  /** Whether this work holds a custom cover; sent to an administrator alone. */
  custom_cover?: boolean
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
    kept_apart: w.kept_apart ?? [],
    book: w.series === null,
    ...(w.custom_cover === undefined ? {} : { custom_cover: w.custom_cover }),
  }
}

/** The value of a group's Automatic choice, which no digest can be. */
export const AUTOMATIC = 'automatic'

/** A group of copies a volume's panel offers a choice of shown copy in. */
export interface CopyGroup {
  /** Each copy offered, by its digest, and the edition its pick names. */
  offered: { sha256: string; key: string }[]
  /** The stored choice: the digest a pick names, else `AUTOMATIC`. */
  stored: string
}

/**
 * Whether `copies`, an edition's, hold a spare: only then is there a copy to
 * choose. An edition of chapters holding none is sent its files all the same,
 * so the panel can say how each came to the volume.
 */
export function holdsSpare(copies: readonly CopyCard[]): boolean {
  return copies.some((c) => !c.shown)
}

/**
 * Group `group` of `editions`: `copies:<key>`, edition `key`'s copies, each
 * set of bytes once as a pick names bytes; or `set:<key>`, the editions of
 * the set keeping key `key`, each its own copy. None where none is drawn,
 * nor for copies holding no spare, which the panel lists with no choice, so
 * no choice is ever sent for them.
 */
export function copyGroupOf(
  editions: EditionCard[],
  group: string,
): CopyGroup | undefined {
  const at = group.indexOf(':')
  const key = group.slice(at + 1)
  if (group.slice(0, at) === 'copies') {
    const copies = editions.find((e) => e.key === key)?.copies ?? []
    if (!holdsSpare(copies)) return undefined
    const digests = [
      ...new Set(copies.filter((c) => !c.chapter).map((c) => c.sha256)),
    ]
    return {
      offered: digests.map((sha256) => ({ sha256, key })),
      stored: copies.find((c) => c.picked)?.sha256 ?? AUTOMATIC,
    }
  }
  const sets = editions.flatMap((e) =>
    e.set?.key === key ? [{ key: e.key, set: e.set as CopySet }] : [],
  )
  if (sets.length < 2) return undefined
  return {
    offered: sets
      .filter(({ set }) => !set.chapter)
      .map(({ key: own, set }) => ({
        sha256: set.sha256,
        key: own,
      })),
    stored: sets.find(({ set }) => set.picked)?.set.sha256 ?? AUTOMATIC,
  }
}

/**
 * What press `what` on volume `title`'s marks, refused with `why` once its
 * panel had closed, says at the head of the page.
 */
function lateSentence(what: string, title: string, why: string): string {
  const at = what.indexOf(':')
  const kind = what.slice(0, at)
  if (kind === 'split') {
    return `${what.slice(at + 1)} was not split off ${title} (${why}).`
  }
  if (kind === 'undo') return `The Split on ${title} was not undone (${why}).`
  return `The copy shown for ${title} was not changed (${why}).`
}

/** `record` without `key`. */
function without<T>(record: Record<string, T>, key: string): Record<string, T> {
  const { [key]: _gone, ...rest } = record
  return rest
}

/**
 * Where focus goes once a press's answer has been read again: the button
 * named `name` of the first of `pairs` drawn, or the copies' radio whose
 * `data-choice` is `choice`, else the panel.
 */
export type Landing =
  | { name: 'split' | 'undo-split'; pairs: number[] }
  | { choice: string }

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
   * The works a panel can be drawn under, as the last read answered: the
   * same array until a read answers again. A volume pressed on in its panel
   * that the next answer leaves out sends focus to `main`.
   */
  works: readonly WorkCard[] | undefined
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
   * screen and is leaving the page all the same, so the open panel, its
   * refusals and the notices go with it.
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
   * closes the open panel and drops its refusals, as a list drawn anew opens
   * none, and keeps every press out, choice held and notice.
   */
  drawn?: unknown
  /**
   * Says a refusal that lands while its panel is not drawn, in place of this
   * hook's own `late`: another hook's `sayLate`, where the page draws one
   * list of notices for the panels of two screens (Library's Continue row
   * and its grid), so they are said in the order they landed.
   */
  onLateRefusal?: (sentence: string) => void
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
  /** For `VolumePanel`'s marks: the reads after a Split, an Undo or a pick answered in `slug`'s panel. */
  rereadAfterMatch: (slug: string, to: Landing) => Promise<void>
  /** For `VolumePanel`'s marks: focus onto the open panel itself. */
  focusPanel: () => void
  /** Each volume's press out on its marks, by slug, as `press` named it. */
  out: Readonly<Record<string, string>>
  /**
   * Why each volume's last press on its marks was refused, by slug, until
   * its panel closes.
   */
  refused: Readonly<Record<string, string>>
  /**
   * The refusals that landed while their panel was not drawn, oldest first,
   * each said once at the head of the page until the page is left, or is
   * shown again from under a reader opened after it was said.
   */
  late: readonly { n: number; sentence: string }[]
  /** Adds `sentence` to `late`: another screen's `onLateRefusal`. */
  sayLate: (sentence: string) => void
  /** Drops `slug`'s refusal, as a new question is asked. */
  forgetRefusal: (slug: string) => void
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
  /**
   * Sends `run` as volume `slug`'s one press out on its marks, unless one
   * is, then reads again; whether it went. `answered` runs as it answers.
   */
  press: (
    slug: string,
    what: string,
    run: () => Promise<Landing>,
    answered?: () => void,
  ) => boolean
  /** The latest choice of shown copy not yet stored, by slug and group. */
  choices: Readonly<Record<string, Readonly<Record<string, string>>>>
  /** Holds `choice` for `slug`'s group `group`, sent once no press is out. */
  chooseCopy: (slug: string, group: string, choice: string) => void
}

/**
 * The state of the panel a screen draws under its tiles: which volume's is
 * open, each volume's detail once read, and every open and close, each once
 * the open editor has saved.
 */
export function useVolumePanel({
  mode,
  works,
  follow,
  laidFor,
  backTo,
  page,
  drawn,
  onLateRefusal,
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
  //
  // **Neither is reset when `works` changes**: a slug names one work wherever
  // it is drawn, so a cached detail stays valid, and a leftover `open` that
  // no tile drawn now carries draws no panel.
  const [detail, setDetail] = useState<Record<string, Detail>>({})
  /** `detail` as last set, for a press sent from outside a render. */
  const detailNow = useRef<Record<string, Detail>>({})
  const putDetail = (
    next: (prev: Record<string, Detail>) => Record<string, Detail>,
  ) => {
    detailNow.current = next(detailNow.current)
    setDetail(detailNow.current)
  }
  // Keep flags through close and failed reads, independently of edition
  // membership. Only an accepted successful read replaces them.
  const [coverFlags, setCoverFlags] = useState<Record<string, CoverFlags>>({})
  // Callers check the request order before handing us a result, so an
  // overtaken success cannot overwrite a confirmed edit.
  const receiveDetail = (slug: string, next: Detail) => {
    putDetail((prev) => ({ ...prev, [slug]: next }))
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
  // A volume's press on its marks, and a choice of copy held behind it, live
  // here rather than in its panel, which a close unmounts: the latest choice
  // must still go, and a panel opened again must not send a second press
  // while one is out. `outNow` and `choicesNow` are read synchronously.
  const [out, setOut] = useState<Record<string, string>>({})
  const outNow = useRef<Set<string>>(new Set())
  const [refused, setRefused] = useState<Record<string, string>>({})
  const [late, setLate] = useState<{ n: number; sentence: string }[]>([])
  /** Tells two late refusals in the same words apart. */
  const lateCount = useRef(0)
  /** `lateCount` as the page was last hidden under a reader. */
  const saidBeforeHide = useRef(0)
  // The Activity that hides the page under a reader runs this cleanup, as it
  // runs the scroll keeper's: a notice said by then is the one the reveal
  // takes away, and one said while hidden is first seen once it is shown.
  useLayoutEffect(
    () => () => {
      saidBeforeHide.current = lateCount.current
    },
    [],
  )
  const sayLate = (sentence: string) => {
    const n = ++lateCount.current
    setLate((prev) => [...prev, { n, sentence }])
  }
  const [choices, setChoices] = useState<
    Record<string, Record<string, string>>
  >({})
  const choicesNow = useRef<Record<string, Record<string, string>>>({})
  /** The choice whose request is out, by slug. */
  const choiceOut = useRef<Record<string, { group: string; choice: string }>>(
    {},
  )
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
  // library, arrives with no panel open and no refusal drawn, and a change
  // waiting on the editor's save is dropped with it: a panel left open would
  // be drawn again, with its refusals, over the page come back to.
  const [arrivals, setArrivals] = useState(0)
  const arrive = () => {
    setOpen(undefined)
    setRefused({})
    setArrivals((n) => n + 1)
  }
  // The refs go as the arrival commits, not in its render: a render dropped
  // before it commits leaves the page drawn with its panel, which a refusal
  // is then drawn in and a change waiting on the editor's save still follows.
  // `leaving` is left: `held` counts it only while it is `choosing`, cleared
  // here, and every later call is a new symbol.
  // biome-ignore lint/correctness/useExhaustiveDependencies: `arrivals` is the trigger; the body writes only refs.
  useLayoutEffect(() => {
    opened.current = undefined
    choosing.current = undefined
  }, [arrivals])
  useOnReveal(() => {
    arrive()
    const hidden = saidBeforeHide.current
    setLate((prev) => prev.filter((one) => one.n > hidden))
  })
  // A move drops every notice too, in the render that draws the page moved to.
  const [arrivedAt, setArrivedAt] = useState(page)
  if (arrivedAt !== page) {
    setArrivedAt(page)
    arrive()
    setLate([])
  }
  // A list of tiles drawn anew, or drawn away, arrives with no panel open
  // and no refusal drawn, as a page does, and keeps the page's notices.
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
        // A refusal answers a press made in its panel and goes as that panel
        // closes, so a panel opened again shows none from before.
        const was = opened.current
        if (was !== undefined && was !== next) {
          setRefused((prev) => without(prev, was))
        }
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
   * sent; then hands `sendChoice` a choice held for `slug`, which may wait on
   * this read.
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
      .then(() => {
        sendChoice(slug)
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

  /**
   * After a Split, an Undo or a pick of volume `slug`'s panel has answered:
   * the views drawn are read again, and the volume's detail with it, since the
   * derive the press ran moves editions between works and copies between
   * editions. Every other volume's detail but the open panel's is dropped,
   * since the derive can have moved its marks too, to be read again as its
   * panel opens. Resolves once the volume's read has landed, so the panel's
   * press is held until it draws the new state.
   */
  const rereadAfterMatch = (slug: string, to: Landing): Promise<void> => {
    onDetailChanged?.(slug)
    if (works !== undefined) pressedOn.current = { slug, from: works }
    void invalidateLibraryViews()
    const shown = opened.current
    // A read still out for a volume whose detail goes was sent before the
    // derive: a number taken for it now keeps it from being drawn, and its
    // panel, opened again, reads anew.
    for (const [one, last] of Object.entries(newestRead.current)) {
      if (one !== slug && one !== shown) newestRead.current[one] = last + 1
    }
    putDetail((prev) =>
      Object.fromEntries(
        Object.entries(prev).filter(([one]) => one === slug || one === shown),
      ),
    )
    const readAgain = (one: string, beforeDraw?: () => void): Promise<void> => {
      const newest = sendRead(one)
      return fetchWork(one)
        .then(detailOf, (err: unknown): Detail => ({ error: messageOf(err) }))
        .then((next) => {
          if (!newest()) return
          beforeDraw?.()
          receiveDetail(one, next)
        })
    }
    // The panel open now, when another volume's, keeps its detail drawn and
    // is read again at once: nothing else reads it while it stays open.
    if (shown !== undefined && shown !== slug) {
      void readAgain(shown)
    }
    return readAgain(slug, () => {
      landing.current = { ...to, slug }
    })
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
    putDetail((prev) => without(prev, slug))
  }

  /** Sets, or with none drops, the choice held for `slug`'s `group`. */
  const putChoice = (slug: string, group: string, choice?: string) => {
    const kept = without(choicesNow.current[slug] ?? {}, group)
    const next = choice === undefined ? kept : { ...kept, [group]: choice }
    choicesNow.current = { ...choicesNow.current, [slug]: next }
    setChoices(choicesNow.current)
  }

  const press = (
    slug: string,
    what: string,
    run: () => Promise<Landing>,
    answered?: () => void,
  ): boolean => {
    if (outNow.current.has(slug)) return false
    outNow.current.add(slug)
    setOut((prev) => ({ ...prev, [slug]: what }))
    setRefused((prev) => without(prev, slug))
    run()
      .then(
        (to) => {
          answered?.()
          return rereadAfterMatch(slug, to)
        },
        (err: unknown) => {
          const sent = choiceOut.current[slug]
          // A refused choice gives way to the stored state.
          if (sent !== undefined) putChoice(slug, sent.group)
          // Said into its panel while that panel is drawn, as `box` is
          // attached only then: not once it has closed, where the page draws
          // no tile for it, or while the page is hidden under a reader. A
          // panel not drawn opens again on the stored state, so the refusal
          // is said on the page instead, as the Configuration screens say one
          // whose form has gone; it names the volume, so it reads true on any
          // page.
          if (opened.current === slug && openPanel.current !== null) {
            setRefused((prev) => ({ ...prev, [slug]: sentenceOf(err) }))
          } else {
            const title = works?.find((w) => w.slug === slug)?.title ?? slug
            const sentence = lateSentence(what, title, sentenceOf(err))
            ;(onLateRefusal ?? sayLate)(sentence)
          }
        },
      )
      .finally(() => {
        outNow.current.delete(slug)
        setOut((prev) => without(prev, slug))
        const sent = choiceOut.current[slug]
        if (sent !== undefined) {
          choiceOut.current = without(choiceOut.current, slug)
          if (choicesNow.current[slug]?.[sent.group] === sent.choice) {
            putChoice(slug, sent.group)
          }
        }
        sendChoice(slug)
      })
    return true
  }

  /**
   * Where focus goes once a choice's answer is drawn: the radio of `group`
   * focus is on now, which a redraw that moves its row can take focus from,
   * else the one for `choice`.
   */
  const choiceLanding = (group: string, choice: string): Landing => {
    const on = document.activeElement
    const now =
      on instanceof HTMLInputElement &&
      on.dataset.choice?.startsWith(`${group}:`) === true
        ? on.dataset.choice
        : undefined
    return { choice: now ?? `${group}:${choice}` }
  }

  /**
   * With no press out on `slug`'s marks, sends the first choice held for it
   * that still differs from the stored state as the volume was last read. A
   * choice whose copy that read no longer offers, or that is stored, or whose
   * read failed, is dropped: a choice is kept only while a press or a read
   * holds it back.
   */
  const sendChoice = (slug: string) => {
    if (outNow.current.has(slug)) return
    const known = detailNow.current[slug]
    const chosen = Object.entries(choicesNow.current[slug] ?? {})
    if (known === undefined) {
      // A derive answered in another volume drops this one's detail, and
      // with it the state the choice must be sent against: a read sent now
      // is made after that derive, and sends the choice as it lands. One
      // already out and still the newest does the same.
      if (chosen.length > 0 && pending.current.get(slug)?.() !== true) {
        readDetail(slug)
      }
      return
    }
    for (const [group, choice] of chosen) {
      const copies =
        'error' in known ? undefined : copyGroupOf(known.editions, group)
      const row = copies?.offered.find((one) => one.sha256 === choice)
      if (
        copies === undefined ||
        choice === copies.stored ||
        (choice !== AUTOMATIC && row === undefined)
      ) {
        putChoice(slug, group)
        continue
      }
      choiceOut.current = { ...choiceOut.current, [slug]: { group, choice } }
      press(
        slug,
        choice === AUTOMATIC ? `unpick:${copies.stored}` : `pick:${choice}`,
        () =>
          (choice === AUTOMATIC || row === undefined
            ? unpickCopy(copies.stored)
            : pickCopy(choice, slug, row.key)
          ).then(() => choiceLanding(group, choice)),
      )
      return
    }
  }

  const chooseCopy = (slug: string, group: string, choice: string) => {
    putChoice(slug, group, choice)
    sendChoice(slug)
  }

  /**
   * Focus onto the open panel itself, where a press of its marks takes away
   * the control that had it.
   */
  const focusPanel = () => {
    if (openPanel.current !== null) landFocus(openPanel.current)
  }

  /**
   * The volume a press of its marks was made on, and the works as drawn
   * then. A derive can empty that volume and delete its work, so the read
   * after the press draws no tile for it, and its panel goes with the
   * control that had focus: focus then goes to the page's `main`, as the
   * skip link's does.
   */
  const pressedOn = useRef<
    { slug: string; from: readonly WorkCard[] } | undefined
  >(undefined)
  useEffect(() => {
    const pressed = pressedOn.current
    if (pressed === undefined || works === undefined) return
    if (works === pressed.from) return
    pressedOn.current = undefined
    if (works.some((w) => w.slug === pressed.slug)) return
    if (document.activeElement !== document.body) return
    const main = document.querySelector<HTMLElement>('.library > main')
    if (main !== null) landFocus(main)
  }, [works])

  /** Where focus goes once `rereadAfterMatch`'s read is drawn. */
  const landing = useRef<(Landing & { slug: string }) | undefined>(undefined)
  // biome-ignore lint/correctness/useExhaustiveDependencies: `detail` is the trigger; the body reads the refs.
  useEffect(() => {
    const to = landing.current
    if (to === undefined) return
    landing.current = undefined
    const box = openPanel.current
    if (box === null || opened.current !== to.slug) return
    // Focus the person has put elsewhere meanwhile stays where they put it;
    // after a choice of copy, anywhere at all, as the radio keeps its own.
    const now = document.activeElement
    if (now !== null && now !== document.body && !box.contains(now)) return
    if ('choice' in to && now !== null && now !== document.body) return
    // A choice's radio is found by its `data-choice` compared, not put in a
    // selector: an edition key is free text, and a `"` or `\` in one would
    // make the selector throw or match nothing.
    const target =
      'pairs' in to
        ? to.pairs
            .map((pair) =>
              box.querySelector<HTMLElement>(
                `button[name="${to.name}"][data-pair="${pair}"]`,
              ),
            )
            .find((button): button is HTMLElement => button !== null)
        : [
            ...box.querySelectorAll<HTMLInputElement>(
              'input[type="radio"][data-choice]',
            ),
          ].find((radio) => radio.dataset.choice === to.choice)
    if (target === undefined) focusPanel()
    else target.focus({ preventScroll: true })
  }, [detail])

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
    rereadAfterMatch,
    focusPanel,
    out,
    refused,
    late,
    sayLate,
    forgetRefusal: (slug) => {
      setRefused((prev) => without(prev, slug))
    },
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
    press,
    choices,
    chooseCopy,
  }
}
