/**
 * A book read as text, with Space swapping to the next edition at the block
 * that shows the same text.
 *
 * Its chrome is the page reader's: `TopBar`, the bottom bar's progress line and
 * readout row (`bars.ts`), and the `Help`, `Settings` and `Account` panels, fed
 * from a registry of its own whose `book-text` module sets the text. Its own
 * panels are `Contents`, `BookSearch`, `NoteEditor`, `NoteList` and
 * `LookupPanel`. Its keys are `BOOK_KEYS` and its modules' own, which `Help`
 * lists.
 *
 * Notes are the page reader's notes document, another edition's marked on the
 * paragraph a swap from them lands on.
 *
 * Where the reader is is the first block whose bottom is below the top of the
 * text, and it is saved as the position's slot, a book edition's slots being
 * its blocks.
 */
import {
  createContext,
  type CSSProperties,
  Fragment,
  memo,
  type ReactNode,
  useCallback,
  useContext,
  useEffect,
  useEffectEvent,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from 'react'
import { flushSync } from 'react-dom'
import { UNSAFE_NavigationContext } from 'react-router'
import {
  BookImageLoading,
  bookImageLoading,
  figureLoading,
  figuresShown,
  OpeningFigures,
} from './bookImageLoading'
import { Account } from './Account'
import {
  getProgressState,
  lookUpAt,
  lookUpWord,
  OPENING_SAVE_WAIT_MS,
  progressSavedWithin,
  putProgress,
  type PutProgressBody,
  type ServerPosition,
  type StoredProgress,
  Unauthenticated,
} from './api'
import { type Destination, destination } from './back'
import { useBackdropClose } from './backdropClose'
import {
  bottomBarStyle,
  bottomChromeClearance,
  readoutStyle,
  readoutTextStyle,
} from './bars'
import {
  BOOK_KEYS,
  type Block,
  type Book,
  blockAt,
  bookImageUrl,
  CARDS_WAIT_MS,
  type CharacterCard,
  charactersText,
  contents,
  imageLinkLabel,
  counterpart,
  editionOrder,
  entryAt,
  type Entry,
  type Excerpt,
  type Figure,
  isPageImage,
  excerpt,
  excerptsIn,
  firstSentences,
  getBook,
  getCharacters,
  charactersBefore,
  lineAt,
  nextEdition,
  openBook,
  pinnedBlocks,
  pinRequest,
  putPin,
  columns,
  comparedKeys,
  sentenceAt,
  sentenceMap,
  sentenceExcerpts,
  sentenceSpan,
  sentenceTexts,
  setUnder,
  span,
  starts,
  through,
} from './book'
import {
  activeSlideTarget,
  awaitsSlideLanding,
  type Anchor,
  addProgress,
  anchorOf,
  bookEndView,
  bringIntoSight,
  cancelTurn,
  canSpreadVertically,
  clearSlideTarget,
  flowOf,
  itemsIn,
  keepsRead,
  kept,
  matchShows,
  movesAnchor,
  offScreen,
  onPage,
  onPageLink,
  onPicture,
  type Pages,
  pagedTurnEdges,
  pagesOf,
  pageTurnedBy,
  placeBookEnd,
  readingAt,
  readPlaced,
  resumeBlock,
  show,
  shows,
  sizeFlows,
  takeSlideLanding,
  topBlock,
  topChild,
  topOf,
  turning,
  turnWithResult,
  whole,
} from './bookPages'
import {
  blockUnits,
  budget,
  FIGURE_UNITS,
  type FlowSpan,
  flowSpans,
  rowStarts,
  textUnits,
} from './bookFlows'
import { chromeRequests, fontsReady, openingRequests } from './bookFonts'
import { LookupPanel, type Looked } from './BookLookup'
import { type LookupSide, seatLookup, unseatLookup } from './bookLookupSeat'
import { saveFile } from './saveFile'
import { SIDEBAR_LAYOUT } from './phoneLayout'
import { NoteEditor, NoteList, SelectionBar } from './BookNotes.tsx'
import type { Note, TextRange } from './notes'
import {
  ankiCsv,
  meaning,
  newNote,
  notesOn,
  offsetAtPoint,
  pieces,
  rangeIn,
  type Selected,
  selectionIn,
  type Shown,
} from './bookNotes'
import {
  blocksNear,
  markLookedUp,
  markMentions,
  mentionPattern,
  mentionRanges,
} from './bookMentions'
import { BookFootnote } from './BookFootnote'
import { BookProgress } from './BookProgress'
import { Linked, Runs } from './BookRuns'
import { BookSearch } from './BookSearch.tsx'
import { type Here, isJapanese, type Match, stepFrom } from './bookSearch'
import { Contents } from './Contents'
import { debounce } from './debounce'
import { useKeyboardBars } from './focus'
import { useReaderFullscreen } from './fullscreen'
import { useGate } from './gate'
import { TAP_HOLD, TAP_SLOP } from './gestures'
import { Help } from './Help'
import { useConstant, useDrawn, usePrefsMap } from './hooks'
import { controlKind, inPanel, type Intent, type ReaderBinding } from './keys'
import { buildRegistry, changeSlice, fieldChanged, sliceFor } from './module'
import { BookSettings } from './BookSettings.tsx'
import {
  bookMotion,
  drawnPageTransition,
  drawnText,
  loadBookPrefs,
  type Margins,
  readingFontFamily,
  showsJapanese,
  shownReset,
  verticalIdle,
} from './bookSettings'
import { BOOK_LAYOUT_WORDS, BOOK_LAYOUTS } from './layouts'
import { work as workDetail, type WorkDetail } from './library'
import {
  bookLayoutModule,
  TWO_PAGES_INTENT,
  TWO_PAGES_KEY,
} from './modules/bookLayout'
import {
  bookNotesModule,
  bookPinsModule,
  LIST_INTENT,
  NEW_INTENT,
  PIN_INTENT,
  REDO_INTENT,
  UNDO_INTENT,
} from './modules/bookNotes'
import {
  bookSearchModule,
  NEXT_INTENT as SEARCH_NEXT,
  PREVIOUS_INTENT as SEARCH_PREVIOUS,
  TOGGLE_INTENT as SEARCH_TOGGLE,
} from './modules/bookSearch'
import {
  type BookTextPrefs,
  bookTextModule,
  isVertical,
  resized,
  stepped,
  TEXT_SIZE_INTENTS,
} from './modules/bookText'
import {
  contentsModule,
  TOGGLE_INTENT as CONTENTS_TOGGLE,
} from './modules/contents'
import { fitModule } from './modules/fit'
import {
  fullscreenModule,
  TOGGLE_INTENT as FULLSCREEN_TOGGLE_INTENT,
} from './modules/fullscreen'
import {
  enabledModules,
  TOGGLE_KEY as HELP_KEY,
  helpModule,
  TOGGLE_INTENT as HELP_TOGGLE,
} from './modules/help'
import { fadeStyle, isAnimating, scheduleFade } from './modules/motion'
import { TOGGLE_INTENT as LOOKUP_TOGGLE, lookupModule } from './modules/lookup'
import { TOGGLE_INTENT as PEEK_TOGGLE, peekModule } from './modules/peek'
import { RATES, READ_INTENT, readAloudModule } from './modules/readAloud'
import { ReadAloudPanel } from './ReadAloudPanel'
import { hasVoice, type Stop, speak } from './speech'
import { readoutRow, timeLine } from './modules/readouts'
import {
  settingsModule,
  TOGGLE_INTENT as SETTINGS_TOGGLE,
} from './modules/settings'
import { DEFAULT_COLOUR, noteColour } from './palette'
import { PositionSaveSession } from './positionSaves'
import {
  type ConflictOfferCopy,
  PositionConflictBanner,
} from './PositionConflictBanner'
import { loadPrefs, savePrefs } from './prefs'
import { resumeIndex } from './reading'
import type { LoadFailure } from './ReaderFailed'
import type { ReaderHostProps } from './ReaderSessionHost'
import {
  atScrollBoundary,
  type BoundaryTrigger,
  isSidewaysWheel,
  leftBoundary,
  pointerAnchor,
  scrollEdges,
  useScrollBoundary,
} from './readerScrollBoundary'
import { takeTapClick } from './tapClick'
import { useDocumentTitle } from './title'
import { wheelNotches } from './viewport'
import { TopBar } from './TopBar'
import { useBookNotes } from './useBookNotes'
import { useVolumeBoundary } from './useVolumeBoundary'
import { saveVisitorPrefs, startingCompared } from './visitorLayout'
import { VolumeBoundaryBanner } from './VolumeBoundaryBanner'
import type { AdjacentVolumeHint } from './nextVolume'
import type { VolumeBoundaryDirection } from './volumeBoundary'
import { beginsWord, headAt, isKorean, wordAt } from './wordAt'

interface Props
  extends Pick<
    ReaderHostProps,
    | 'narrow'
    | 'staged'
    | 'inputLocked'
    | 'handoff'
    | 'onReady'
    | 'onStageError'
    | 'onVolumeTransition'
  > {
  work: string
  /** The way out (`back.ts`), and what it is called: the library where none is given. */
  onLeave: () => void
  leaveTo?: Destination
  /** As `App`'s: whether the way out goes to the series page, which the series name then takes. */
  leavesToSeries?: boolean
  /** As `App`'s: the work's series from the library's answer, as it lands (O431). */
  onSeries?: (series: WorkDetail['series']) => void
  /** As `App`'s: whether "Back from reading" was "Series page" as the reader opened, for the help's `L` row (O431). */
  putsSeriesUnder?: boolean
  /** As `App`'s, called once its text is first drawn. */
  onDrawn?: () => void
}

interface Place {
  edition: string
  block: number
  /** The character of the block's words to keep on screen: `Anchor.at`. */
  at?: number
  /** The figure kept at the top instead: `Anchor.figure`. */
  figure?: number
  /** How far into what is kept the screen starts: `Anchor.into`. */
  into?: number
  /** The character of the column read kept on the page: `Anchor.read`. */
  read?: Anchor['read']
  /** The block the book was left at, as it opens: placed by its own words where `keepsRead` holds. */
  saved?: boolean
  /** The same reading move can settle again after an image or a set-in. */
  settleAgain?: ReadingMove
  /** The look-up's narrower layout does not change the reading position. */
  temporary?: boolean
  /**
   * Laid out again where it stands, by a text size, a setting, a pin, a window
   * size, an image or a docked panel's set-in, rather than moved to: a match
   * gone to stays held through it, whatever page the new layout shows.
   */
  relaid?: boolean
}

type Panel =
  | 'help'
  | 'settings'
  | 'account'
  | 'contents'
  | 'search'
  | 'note'
  | 'notes'
  | 'lookup'
  | 'read-aloud'

/** The panels docked beside the text, rather than set over it as a dialog. */
const DOCKED: ReadonlySet<Panel> = new Set<Panel>([
  'help',
  'contents',
  'search',
  'note',
  'notes',
  'lookup',
  'read-aloud',
])

/**
 * Whether the window is in the sidebar layout, where `book.css` sets the text
 * in beside a docked panel. Asked as the reader draws, which a panel opened or
 * closed and a resize both make it do. jsdom has no `matchMedia`, and is
 * taken to be in it.
 */
function sidebarLayout(): boolean {
  return (
    typeof window.matchMedia !== 'function' ||
    window.matchMedia(SIDEBAR_LAYOUT).matches
  )
}

/**
 * `place` sent back to `anchor`, for what moved the text from under it. A place
 * still to be committed stays: the anchor is the place before it until that
 * commit, which sets the new place out as the text is laid out by then. The
 * place put back is `relaid`: the reader has not moved.
 */
function backTo(
  place: Place | undefined,
  committed: Place | undefined,
  anchor: Anchor,
  settleAgain?: ReadingMove,
  temporary?: boolean,
): Place | undefined {
  return place && place === committed
    ? {
        edition: place.edition,
        ...anchor,
        relaid: true,
        settleAgain,
        temporary,
      }
    : place
}

/**
 * The inputs `controlKind` counts as text that type nothing, which in a panel
 * let Escape through; the page reader keeps `controlKind`'s rule unchanged.
 */
const ESCAPING_INPUTS = new Set(['range', 'radio', 'select-one'])

/** The panel each module's toggle key opens and closes. */
const PANELS: Record<string, Panel> = {
  [SETTINGS_TOGGLE]: 'settings',
  [HELP_TOGGLE]: 'help',
  [CONTENTS_TOGGLE]: 'contents',
  [SEARCH_TOGGLE]: 'search',
  [LIST_INTENT]: 'notes',
}

/**
 * The most characters one move of scrolled text by hand may carry and still
 * count as reading, so a drag of the scrollbar past chapters is not; a jump by
 * the contents, the progress line or a swap counts nothing, `place` having
 * moved the block counted from with it. A guess at a screen's worth, which may
 * be short of one at small text in a tall window (O324). In pages a turn counts
 * whatever it carries, and nothing else does (`turning`).
 */
const MOST_READ_AT_ONCE = 3000

/**
 * How long scrolling must stop before the position is saved. Longer than the
 * page reader's `PROGRESS_DEBOUNCE_MS`, which waits out a burst of arrow
 * presses: a scrolled text sends a stream of scroll events for as long as it
 * moves, and a slow steady scroll should not write at every pause for breath.
 */
const SAVE_AFTER_MS = 1000

/** Quiet period after a scroll event before considering the gesture settled. */
const SCROLL_SETTLE_MS = 150

/** Maximum automatic 409 retries per turn to bound pathological servers. */
const MAX_CONFLICT_RESENDS = 2

/** Maximum wait for an active vertical slide when settling after a 409 banner. */
const SLIDE_BANNER_WAIT_MS = 600

interface ConflictBannerState {
  key: number
  copy: ConflictOfferCopy
  offered: ServerPosition
  answer: readonly ServerPosition[]
  cleared?: string
  refusedEdition: string
  saveSession: PositionSaveSession
}

/**
 * How soon a second tap must follow the first to make them a double tap.
 * Like `gestures.ts`' figures, this and the ones below were chosen by hand
 * while reading, not measured; one that feels wrong is changed here.
 */
const DOUBLE_TAP_MS = 300

/**
 * How far from a look-up's tap, along either axis, a tap off the text can land
 * and still be its second: about half a fingertip. Further off it is a press
 * of whatever it landed on, which may be a control the reader went straight to.
 */
const DOUBLE_TAP_REACH = 24

/**
 * How long a tap waits before acting, so the second tap of a quick double tap
 * stops it before the bars move.
 */
const TAP_MS = 200

/** How long a swap's blocks stay lit: long enough to find where it landed. */
const LIT_MS = 1500

/** How long a swap's light takes to fade, with motion on. */
const LIT_FADE_MS = 600

/** How long a transient reader notice stays up before clearing itself. */
const NOTICE_MS = 4000
const NO_OPENING_FIGURES: ReadonlySet<string> = new Set()

/**
 * What key `key`'s `intent` is in vertical text, which is read leftward: ←
 * steps on and → back. Page Down and Up step as they do in any book.
 */
function readLeftward(key: string, intent: Intent): Intent {
  if (intent.kind !== 'step') return intent
  if (key !== 'ArrowLeft' && key !== 'ArrowRight') return intent
  return { kind: 'step', by: intent.by === 1 ? -1 : 1 }
}

/**
 * `BOOK_KEYS` as Help lists them. In vertical text each step key sits in the
 * row of the step `readLeftward` makes of it, so a row's words say what its
 * keys do there.
 */
function helpKeys(vertical: boolean): ReaderBinding[] {
  if (!vertical) return BOOK_KEYS
  const stepping = BOOK_KEYS.flatMap((b) =>
    b.keys.map((key, at) => {
      const intent = b.resolve(key, [])
      const read = intent && readLeftward(key, intent)
      return { key, at, by: read?.kind === 'step' ? read.by : undefined }
    }),
  )
  return BOOK_KEYS.map((b) => {
    const intent = b.resolve(b.keys[0] ?? '', [])
    if (intent?.kind !== 'step') return b
    const keys = stepping
      .filter((s) => s.by === intent.by)
      .sort((x, y) => x.at - y.at)
      .map((s) => s.key)
    return { ...b, keys }
  })
}

const registry = buildRegistry([
  fullscreenModule,
  settingsModule,
  helpModule,
  bookTextModule,
  bookLayoutModule,
  contentsModule,
  bookSearchModule,
  peekModule,
  readAloudModule,
  bookNotesModule,
  bookPinsModule,
  lookupModule,
])
const visitorRegistry = startingCompared(registry)

/**
 * Whether `to` lays the text out otherwise than `from` does: any setting of
 * the Text or Layout sections but the page's colour. Any other change leaves
 * every line where it is, so the reader's place is left alone with it.
 */
function laysOutAfresh(
  from: Record<string, object>,
  to: Record<string, object>,
): boolean {
  const fields = (map: Record<string, object>): Record<string, unknown> => ({
    ...sliceFor(map, bookTextModule),
    ...sliceFor(map, bookLayoutModule),
    page: undefined,
    pageTransition: undefined,
  })
  const [before, after] = [fields(from), fields(to)]
  return Object.keys(after).some((key) => before[key] !== after[key])
}

/** A change to the prefs map, as its setter takes one. */
type PrefsChange = (map: Record<string, object>) => Record<string, object>

/** What starts an input. Not `click`: it is heard once its radio button or switch has changed, and text laid out then would put that back unseen. */
const INPUTS = ['pointerdown', 'keydown', 'wheel']

/**
 * Runs `run` once the browser has drawn what is in the document now: a
 * timer set within a frame is heard after that frame is drawn. Returns its
 * cancelling.
 */
function afterDrawn(run: () => void): () => void {
  let timer: number | undefined
  const frame = requestAnimationFrame(() => {
    timer = window.setTimeout(run)
  })
  return () => {
    cancelAnimationFrame(frame)
    window.clearTimeout(timer)
  }
}

/**
 * The prefs with the look-up mode turned on or off. Anything stored but
 * `true` reads as off, so a press turns it on.
 */
const lookupToggled = (map: Record<string, object>) =>
  changeSlice(map, lookupModule, (p) => ({ ...p, on: p.on !== true }))

/**
 * The prefs with two pages turned on or off. Anything stored but `true`
 * reads as off, as the look-up mode's does, so a press turns it on.
 */
const twoPagesToggled = (map: Record<string, object>) =>
  changeSlice(map, bookLayoutModule, (p) => ({
    ...p,
    twoPages: p.twoPages !== true,
  }))

/**
 * A count of pages as the readout words it: `page 3 of 9`, or a spread's
 * two, `pages 4–5 of 9`.
 */
function pageWords({
  at,
  to,
  of,
}: {
  at: number
  to?: number
  of: number
}): string {
  return to === undefined ? `page ${at} of ${of}` : `pages ${at}–${to} of ${of}`
}

/**
 * Whether an edition opens on a cover: its first figure before block 0 is a
 * page image, the page a fresh open lands on (O573). Two pages set it alone
 * on its own side.
 */
function opensOnCover(figures: Figure[] = []): boolean {
  const first = figures.find((figure) => figure.before === 0)
  return first !== undefined && isPageImage(first)
}

const rootStyle: CSSProperties = {
  display: 'flex',
  flexDirection: 'column',
  height: '100%',
  position: 'relative',
}

/**
 * The code the server files its Japanese dictionary under. An edition's own
 * tag may be `jpn` or `und`, and the server would look for a dictionary of
 * that name. With no tag the reader would ask for none at all.
 */
const JAPANESE_DICTIONARY = 'ja'

const LOOK_UP_PANEL = '[role="dialog"][aria-label="Look up"]'

/** The look-up's panel in the reader `text` is drawn in, if it is open. */
const lookUpPanelOf = (text: HTMLElement | null) =>
  text?.closest('.book-reader')?.querySelector<HTMLElement>(LOOK_UP_PANEL)

/** How far a text is scrolled. */
type ScrollSpot = { left: number; top: number }

type ProgressView = {
  host: HTMLElement
  edition: string
  revision: string | undefined
  lastBlock: number
}

/** A changed scroll range can itself move the viewport without any input. */
const scrollRange = (host: HTMLElement) =>
  `${host.clientWidth}:${host.clientHeight}:${host.scrollWidth}:${host.scrollHeight}`

const WHEEL_SCROLL_MS = 300

type WheelScroll = ScrollSpot & {
  event: WheelEvent
  range: string
  until: number
  destination?: Anchor
}

function followsWheel(host: HTMLElement, range: string, wheel?: WheelScroll) {
  if (
    !wheel ||
    wheel.range !== range ||
    wheel.event.defaultPrevented ||
    performance.now() > wheel.until
  ) {
    return false
  }
  return (
    (host.scrollLeft - wheel.left) * wheel.event.deltaX > 0 ||
    (host.scrollTop - wheel.top) * wheel.event.deltaY > 0
  )
}

function wheelBeforeReflow(range: string, wheel?: WheelScroll) {
  return wheel && wheel.range !== range && performance.now() <= wheel.until
    ? wheel.destination
    : undefined
}

const sameProgressView = (a: ProgressView, b: ProgressView) =>
  a.host === b.host && a.edition === b.edition && a.revision === b.revision

type ReadingMove = {
  view: ProgressView
  fresh: boolean
  end?: ReturnType<typeof bookEndView>
  saved?: StoredProgress
}

const awaitsEnd = (move: ReadingMove) =>
  move.end === undefined || move.end === 'pending' || move.end === 'covered'

/** A word being looked up. */
type LookingUp = {
  /** The edition the block is of, which a swap may since have left. */
  edition: string
  block: number
  range: TextRange
  word: string
  lang: string | null
  /**
   * How a tap looked it up, its range selected once known: by the run of
   * letters tapped, a Korean run with the digits joined to it, or as the
   * longest word from the character tapped, whose answer is `looked`.
   */
  tap?: 'word' | 'longest'
  /**
   * Whether a selection looked up had already left the screen, both of its
   * ends, which the reader scrolled on from: the look-up then leaves the
   * place alone.
   */
  offScreen?: boolean
}

/**
 * Whether `now` is the answer to the tap `was` asked with: the character
 * tapped, run on to the longest word found from it. Still the same word.
 */
const answers = (was: LookingUp, now: LookingUp) =>
  was.tap === 'longest' &&
  now.tap === 'longest' &&
  was.range.start === was.range.end &&
  was.edition === now.edition &&
  was.block === now.block &&
  was.range.start === now.range.start

/**
 * What the look-up panel draws while it holds its first draw for the cards:
 * one object throughout, so that the sight check, run for each answer drawn,
 * runs as the hold ends and not as the dictionary's answer lands under it.
 */
const HOLDING: Looked = { kind: 'looking' }

/** Whether `text` is scrolled to exactly `spot`. */
const scrolledTo = (text: HTMLElement | null, spot?: ScrollSpot) =>
  spot?.left === text?.scrollLeft && spot?.top === text?.scrollTop

/** What a scroll by hand can begin with. */
const HAND_EVENTS = ['wheel', 'touchstart', 'pointerdown', 'keydown'] as const

/**
 * Whether `text` is no further from `spot` than a font landing can put it.
 * Chromium's scroll anchoring then moves the text a few pixels, and sends a
 * scroll no different from the reader's. So until the reader's hand is seen,
 * anything under a line is taken for the browser's, which costs no place worth
 * saving; after it a pixel is, or a slow scroll by hand would be lost.
 */
const nudgedFrom = (
  text: HTMLElement,
  spot: ScrollSpot | undefined,
  handSeen: boolean,
) => {
  if (spot === undefined || spot.top !== text.scrollTop) return false
  const by = Math.abs(spot.left - text.scrollLeft)
  return (
    by <= 1 ||
    (!handSeen && by < Number.parseFloat(getComputedStyle(text).lineHeight))
  )
}

/** What a look-up is on: until its answer, the character tapped. */
const litRange = ({ range, word }: LookingUp): TextRange =>
  range.start < range.end
    ? range
    : { start: range.start, end: range.start + word.length }

/**
 * What a tap's look-up lights: its word, and with it the name its cards are
 * for, which runs `name` units from `from` units after the word's start,
 * or before it where `from` is below 0. Never less than the word, which is
 * still what the dictionary's answer is for, and has the particle a name
 * can end before.
 */
const lightRange = ({ range }: LookingUp, name = 0, from = 0): TextRange => {
  if (name <= 0) return range
  const start = Math.max(0, range.start + from)
  return {
    start: Math.min(range.start, start),
    end: Math.max(range.end, start + name),
  }
}

export function BookReader({
  work,
  onLeave,
  leaveTo = destination('/'),
  leavesToSeries = false,
  onSeries,
  putsSeriesUnder = true,
  onDrawn,
  narrow,
  staged = false,
  inputLocked = false,
  handoff,
  onReady,
  onStageError,
  onVolumeTransition,
}: Props) {
  const gate = useGate()
  const navContext = useContext(UNSAFE_NavigationContext)
  const drawn = useDrawn()
  const [book, setBook] = useState<Book>()
  const bookRef = useRef(book)
  bookRef.current = book
  const [failed, setFailed] = useState<string>()
  const interactive = !staged && !inputLocked
  const input = useRef({ staged, interactive })
  input.current = { staged, interactive }
  const [place, setPlace] = useState<Place>()
  const placeRef = useRef(place)
  placeRef.current = place
  const saveSessionRef = useRef<PositionSaveSession | undefined>(undefined)
  const [conflictBanner, setConflictBanner] = useState<ConflictBannerState>()
  const conflictBannerRef = useRef<ConflictBannerState | undefined>(undefined)
  const bannerKeyRef = useRef(0)
  const scrollingNowRef = useRef(false)
  const ignoreScrollForBannerRef = useRef(false)
  const slideWaitUntilRef = useRef(0)
  const scrollSettleTimerRef = useRef<
    ReturnType<typeof setTimeout> | undefined
  >(undefined)
  const placingSync = useRef(false)
  const clearConflictBanner = useConstant(() => () => {
    conflictBannerRef.current = undefined
    ignoreScrollForBannerRef.current = false
    slideWaitUntilRef.current = 0
    setConflictBanner(undefined)
  })
  const clearConflictAfterScroll = useConstant(() => (): boolean => {
    if (!conflictBannerRef.current) return false
    if (ignoreScrollForBannerRef.current) return true
    clearConflictBanner()
    return false
  })
  const [top, setTop] = useState(0)
  const [bars, setBars] = useState(false)
  const keyboardBars = useKeyboardBars(interactive)
  const fullscreen = useReaderFullscreen(staged, interactive)
  const [panel, setPanel] = useState<Panel>()
  const docked = panel !== undefined && DOCKED.has(panel)
  const [peek, setPeek] = useState<Peeked>()
  const [paired, setPaired] = useState<Paired>()
  const [lit, setLit] = useState<[number, number]>()
  // The search's matches, and the one last gone to, drawn until a tap and
  // kept after it for `]` and `[` to step on from.
  const [matches, setMatches] = useState<Match[]>([])
  const [found, setFound] = useState<{ match: Match; drawn: boolean }>()
  const foundDrawn = found?.drawn ? found.match : undefined
  const [figure, setFigure] = useState<{ src: string; alt: string }>()
  const [footnote, setFootnote] = useState<{
    edition: string
    block: number
    near: { left: number; right: number; top: number; bottom: number }
  }>()
  // Where the reader was before an in-book link took them on, for Back.
  const [back, setBack] = useState<Place>()
  const visitor = gate?.who.visitor === true
  const [prefs, setPrefs] = usePrefsMap(
    (visitor ? visitorRegistry : registry).all(),
    loadBookPrefs,
    visitor ? saveVisitorPrefs : savePrefs,
  )
  // Whether a page image, or a figure opened full size, may be drawn larger
  // than its own size: the comic reader's upscale-to-fit, so a cover reads
  // alike in either reader, and a small figure opens as large as the screen
  // lets it be. Its control is in the comic reader's settings, not the
  // book's, so it cannot change while a book is open: read once, as the comic
  // reader reads it.
  const [upscale] = useState(
    () => loadPrefs(fitModule.id, fitModule.defaults).upscaleToFit,
  )
  const text = useRef<HTMLDivElement>(null)
  const anchor = useRef<Anchor>({ block: 0, at: 0 })
  // The place last committed, which the anchor belongs to: `backTo`.
  const placedBefore = useRef<Place>(undefined)
  // Where the last placing left the text scrolled. The scroll it sends is not
  // the reader's: an anchor taken afresh there is the start of its line as
  // the text is laid out now, so a panel opened and closed beside text it
  // sets in would take the reader back a line each time.
  const placedAt = useRef<ScrollSpot>(undefined)
  // Where the sight check last left the text, whose scroll is not the reader's
  // either, and whether the reader has gone on since the look-up was asked: an
  // answer landing after that must not take them back to the word.
  const sightLeft = useRef<ScrollSpot>(undefined)
  const movedOn = useRef(false)
  // Where the sight check's scroll is still to be heard, set only when it
  // moved the text: a change of scroll always sends one scroll event, which
  // takes this whatever it finds, so a hand move landing on that spot later is
  // the reader's. Not `sightLeft`, which stays and a reader can scroll back to.
  const sightScroll = useRef<ScrollSpot>(undefined)
  // Where a font that has landed left the text, nudged, its scroll still to be
  // heard: the last one's comes when no font is loading any more.
  const nudgeScroll = useRef<ScrollSpot>(undefined)
  // Whether the reader has touched anything while this book took input: a hand
  // on the volume before it is not one on a staged book. Never unset: a flick
  // goes on scrolling long after the finger that began it.
  const handSeen = useRef(false)
  useLayoutEffect(() => {
    if (!interactive) return
    const seen = () => {
      handSeen.current = true
    }
    const options = { capture: true, passive: true }
    for (const type of HAND_EVENTS) window.addEventListener(type, seen, options)
    return () => {
      for (const type of HAND_EVENTS) {
        window.removeEventListener(type, seen, options)
      }
    }
  }, [interactive])
  // The match a step placed, until a hand move or a navigation ends the hold,
  // which the text laid out again keeps (`Place.relaid`): what `steppedFrom`
  // goes on from, whether or not its words can be seen.
  const heldMatch = useRef<Match>(undefined)
  const progressView = useRef<ProgressView>(undefined)
  const progressRange = useRef('')
  const progressLeft = useRef(0)
  const wheelScroll = useRef<WheelScroll>(undefined)
  const readingMove = useRef<ReadingMove>(undefined)
  const observationFrame = useRef(0)
  const readingPlace = useRef<Place>(undefined)
  const freshPlace = useRef<Place>(undefined)
  const restoreEnd = useRef<StoredProgress>(undefined)
  const landAtEnd = useRef(false)
  const savedPosition = useRef<StoredProgress>(undefined)
  const readingPosition = useRef<StoredProgress>(undefined)
  const pressed = useRef<{
    x: number
    y: number
    at: number
    covered: boolean
  }>(undefined)
  // Where the last press anywhere on the reader was, which `pressed` is only
  // for the text: the second tap of a double tap may land on anything.
  const pressedOnReader = useRef<{ x: number; y: number }>(undefined)
  const lastTap = useRef<{
    at: number
    toggledBars: boolean
    /**
     * What a tap that looked up was on, for the second of a double tap, and
     * where it landed, which that second must be near if it is off the text.
     */
    lookedUp?: Tapped & { x: number; y: number }
    /**
     * What a tap that toggled the bars was on, so a second tap within
     * `DOUBLE_TAP_MS` still undoes the bars and peeks even if a newly drawn
     * bar now covers that point.
     */
    tapped?: Tapped & { x: number; y: number }
  }>(undefined)
  const tapWait = useRef<number>(undefined)
  useEffect(() => () => window.clearTimeout(tapWait.current), [])
  useLayoutEffect(() => {
    if (interactive) return
    window.clearTimeout(tapWait.current)
    tapWait.current = undefined
    pressed.current = undefined
    pressedOnReader.current = undefined
    lastTap.current = undefined
  }, [interactive])
  // A panel a tap opened can open under the finger. For as long as the next
  // tap could be that tap's second it lets taps through to the text, or the
  // second would press whatever the panel drew there, Save word among them.
  const [tapsPass, setTapsPass] = useState(false)
  const tapsPassWait = useRef<number>(undefined)
  useEffect(() => () => window.clearTimeout(tapsPassWait.current), [])
  const notes = useBookNotes(work, gate?.who.user_id)
  const [openNote, setOpenNote] = useState<string>()
  const [selected, setSelected] = useState<Selected>()
  const [pinning, setPinning] = useState<{ left?: number }>()
  const [notice, setNotice] = useState<{ text: string; id: number }>()
  const noticeId = useRef(0)
  const showNotice = useCallback((text?: string) => {
    noticeId.current += 1
    setNotice(text ? { text, id: noticeId.current } : undefined)
  }, [])
  useEffect(() => {
    if (!notice) return
    const timer = window.setTimeout(() => {
      setNotice((current) => (current?.id === notice.id ? undefined : current))
    }, NOTICE_MS)
    return () => window.clearTimeout(timer)
  }, [notice])
  const [lookingUp, setLookingUp] = useState<LookingUp>()
  const [looked, setLooked] = useState<Looked>({ kind: 'looking' })
  // Each look-up a tap or a selection starts is numbered, so a longest word
  // answered after a later look-up, or after the panel closed, is dropped.
  const asking = useRef(0)
  // The characters asked again for the same look-up, by the switch for
  // earlier books, are numbered too, so the answer to the ask they replace is
  // dropped; theirs is drawn even after the wait, the reader having asked.
  const cardsAsked = useRef(0)
  const lastAsked = useRef<{ block: number; from: string; before: string }>(
    undefined,
  )
  // The cards of the look-up `asking` numbers, where its edition has
  // character data. The panel holds its first draw until they and the
  // dictionary's outcome are both in, so that nothing drawn moves when the
  // cards come; `waited` once `CARDS_WAIT_MS` has passed since that outcome,
  // which ends the hold with no cards and drops a later answer. Asked for
  // where the look-up starts: the Japanese answer replaces `lookingUp`, so an
  // effect on it would ask twice.
  const [named, setNamed] = useState<{
    cards?: CharacterCard[]
    start?: number
    length?: number
    waited?: true
  }>()
  const holding =
    named !== undefined &&
    (named.cards === undefined || looked.kind === 'looking')
  const lookedDrawn = holding ? HOLDING : looked
  const cardsDrawn = holding ? undefined : named?.cards
  // How much of the text the name on the cards drawn takes, from where the
  // look-up starts: the light on the word runs on over it as the cards show.
  const nameLength = cardsDrawn?.length ? named?.length : undefined
  const nameStart = nameLength === undefined ? undefined : named?.start
  useEffect(() => {
    if (!named || named.cards || looked.kind === 'looking') return
    const wait = window.setTimeout(
      () => setNamed({ cards: [], waited: true }),
      CARDS_WAIT_MS,
    )
    return () => window.clearTimeout(wait)
  }, [named, looked])
  // The selection a tap set over the word it looked up, let go of when the
  // look-up closes only if the reader has not selected something else since.
  const light = useRef<Range>(undefined)
  useEffect(() => {
    if (panel === 'lookup') return
    asking.current += 1
    letGo(light.current)
    light.current = undefined
  }, [panel])
  // After the panel has taken focus, which may let go of a selection. Only
  // while the edition asked in is drawn: its offsets mean other words in another.
  // biome-ignore lint/correctness/useExhaustiveDependencies: a look-up lights its word as it starts or is answered, and again as its cards say how far the name runs; a swap alone must not light again the word of one since closed, and neither must the panel closing.
  useEffect(() => {
    // The cards can be drawn after the panel has closed, when the dictionary
    // answers a hold late: that must light nothing.
    if (!lookingUp?.tap || panel !== 'lookup') return
    const range = lightRange(lookingUp, nameLength, nameStart)
    letGo(light.current)
    light.current =
      range.start < range.end && lookingUp.edition === place?.edition
        ? selectRange(text.current, lookingUp.block, range)
        : undefined
  }, [lookingUp, nameLength, nameStart])
  useEffect(() => {
    if (!lookingUp || lookingUp.tap === 'longest') return
    if (!lookingUp.lang) {
      setLooked({ kind: 'none', lang: 'a book that names no language' })
      return
    }
    let live = true
    const lang = lookingUp.lang
    setLooked({ kind: 'looking' })
    lookUpWord(lang, lookingUp.word)
      .then((entries) => {
        if (!live) return
        setLooked(entries ? { kind: 'found', entries } : { kind: 'none', lang })
      })
      .catch((why: unknown) => {
        if (live) setLooked({ kind: 'failed', why: String(why) })
      })
    return () => {
      live = false
    }
  }, [lookingUp])
  // The sentence being read aloud, numbered through the edition.
  const [speaking, setSpeaking] = useState<number>()
  const stopReading = useRef<Stop>(undefined)
  const [aloud, setAloud] = useState(false)
  // The sentence a speed changed while reading reads on from: `speaking`'s,
  // but set as a reading begins too, before the voice has started anything.
  const aloudAt = useRef(0)
  const session = useRef({
    started: Date.now(),
    paced: { since: Date.now(), read: 0 },
  })
  const admin = gate?.who.admin === true

  const motion = bookMotion(
    window.matchMedia?.('(prefers-reduced-motion: reduce)').matches === true,
  )
  // Stored values are not checked on reading, and the button is drawn pressed
  // only for `true`: any other value would look up with the button off.
  const lookupOn = sliceFor(prefs, lookupModule).on === true
  const typeset = drawnText(sliceFor(prefs, bookTextModule))
  const {
    mode,
    paged: pagedPref,
    twoPages,
    chapterBreaks,
    hideTranslation,
    pageTransition: pageTransitionPref,
  } = sliceFor(prefs, bookLayoutModule)
  const pageTransition = drawnPageTransition(pageTransitionPref)
  useEffect(() => {
    void pageTransition
    cancelTurn(text.current)
  }, [pageTransition])
  const [pages, setPages] = useState<Pages>()
  const animating = isAnimating(motion)
  const [shown, setShown] = useState(!animating)
  useEffect(() => scheduleFade(bars, animating, setShown), [bars, animating])
  useDocumentTitle(book?.title, !staged)

  // Warm the reader chrome fonts once the book loads so the first click that
  // opens the bars or editions menu after a hard refresh does not flash
  // fallback glyphs while webfonts fetch.
  useEffect(() => {
    if (book) void fontsReady(chromeRequests(book))
  }, [book])

  useEffect(() => {
    if (!lit) return
    const done = window.setTimeout(() => setLit(undefined), LIT_MS)
    return () => window.clearTimeout(done)
  }, [lit])

  // Built once an edition, a light and a peek, since every scroll draws the
  // reader again and an edition runs to thousands of blocks.
  const edition = book && place ? book.editions[place.edition] : undefined
  const editionRef = useRef(edition)
  editionRef.current = edition
  const editionKey = place?.edition ?? ''
  const lastBlock = edition ? edition.blocks.length - 1 : 0
  // What hangs on the edition alone is keyed by it rather than by `place`,
  // which changes with every placing: a size step, a resize or a panel set
  // in would otherwise rebuild every block of the book.
  const shownEdition = place?.edition
  const { furigana } = typeset
  const layout = useMemo(
    () =>
      edition && {
        entries: contents(edition.blocks),
        at: starts(edition.blocks),
      },
    [edition],
  )
  // What the pages were last counted by, the contents and the block at the
  // top, for a count made between those, as an image's `load` or `error`
  // asks. Set where they are counted and not as the reader is drawn: a
  // scroll's own drawing can come after the frame that count waits for, and
  // the block drawn then would be the chapter the reader has turned out of.
  const counted = useRef<{ entries: Entry[]; top: number }>({
    entries: [],
    top: 0,
  })
  const firsts = useMemo(
    () => edition && firstSentences(edition.blocks),
    [edition],
  )
  const peeked = useMemo(() => {
    if (!book || !shownEdition || !peek) return undefined
    const to = nextEdition(book, shownEdition)
    const other = book.editions[to]
    const texts =
      peek.sentence === undefined
        ? other.blocks
            .slice(...span(book, shownEdition, to, peek.block))
            .map((b) => [excerpt(b, [0, b.text.length])])
        : [
            excerptsIn(
              other,
              sentenceSpan(book, shownEdition, to, peek.sentence),
            ),
          ].filter((group) => group.length > 0)
    return {
      block: peek.block,
      work,
      edition: to,
      imageVersion: other.image_version,
      furigana,
      label: other.label,
      language: other.language,
      texts,
    }
  }, [book, shownEdition, peek, work, furigana])
  const other =
    book && place && editionOrder(book).length > 1
      ? nextEdition(book, place.edition)
      : undefined
  const comparing = mode === 'compare' && other !== undefined
  // The editions compared besides the one read, kept a work at a time in
  // this browser, since one book's editions are not another's.
  const [others, setOthers] = useState<string[]>(() => keptColumns(work))
  useEffect(() => {
    try {
      localStorage.setItem(columnsKey(work), JSON.stringify(others))
    } catch {
      // Remembered where storage allows, and chosen again where not.
    }
  }, [work, others])
  const columnKeys = useMemo(
    () =>
      book && shownEdition ? comparedKeys(book, shownEdition, others) : [],
    [book, shownEdition, others],
  )
  // The layout a book opens in, read once its answers are in: choosing another
  // must not open it again.
  const opensIn = {
    mode,
    others,
    paged: pagedPref,
    typeface: typeset.typeface,
    writingDirection: typeset.writingDirection,
    furigana,
  }
  const openingLayout = useRef(opensIn)
  openingLayout.current = opensIn
  // A swap to a compared edition puts it first and the one left in its place.
  const lastRead = useRef<string>(undefined)
  useLayoutEffect(() => {
    const left = lastRead.current
    const now = shownEdition
    lastRead.current = now
    if (!book || !left || !now || left === now) return
    setOthers((kept) => {
      // With no columns chosen, the one shown is the edition after the one
      // read, which a swap to it would leave for the edition after that.
      const chosen = kept.some((k) => k in book.editions && k !== left)
      if (!chosen)
        return comparing && nextEdition(book, left) === now ? [left] : kept
      return kept.map((k) => (k === now ? left : k))
    })
  }, [book, shownEdition, comparing])
  const pinnable = comparing && columnKeys.length === 2
  const interlinear = mode === 'interlinear' && other !== undefined
  const japanese = useMemo(() => edition && isJapanese(edition), [edition])
  // Compared or interlinear, editions sit side by side or line by line, which
  // a column of vertical text beside a horizontal one cannot.
  const vertical =
    !comparing &&
    !interlinear &&
    isVertical(
      typeset.writingDirection,
      japanese === true,
      edition?.page_progression_direction,
    )
  const verticalSlide = vertical && pagedPref && pageTransition === 'slide'
  // Two pages side by side are pages, so only paged, and not compared, whose
  // columns already share the width. Vertical, only where the browser has an
  // engine setting for it; elsewhere the choice is kept and its switch says
  // why it does nothing.
  const spreadable =
    pagedPref && !comparing && (!vertical || canSpreadVertically())
  const spread = spreadable && twoPages === true
  const [revealed, setRevealed] = useState<ReadonlySet<number>>(new Set())
  // Each sentence's translation, worked out once an edition rather than a
  // sentence at a time, since an interlinear book sets one under every one.
  const under = useMemo(
    () =>
      interlinear && book && shownEdition && other
        ? {
            map: sentenceMap(book, shownEdition, other),
            texts: sentenceExcerpts(book.editions[other]),
            edition: other,
            imageVersion: book.editions[other].image_version,
            language: book.editions[other].language,
          }
        : undefined,
    [interlinear, book, shownEdition, other],
  )
  // Paged, the book is cut into flows, each a box of whole pages, since a
  // browser stops painting one box past a length a long book reaches
  // (`bookFlows.ts`), and with Start chapters on a new page each file opens
  // a flow of its own, so a chapter opens a page. Scrolled, nothing is cut
  // into pages: one flow holds all. Anything stored but `false` reads as
  // the setting's default, on.
  const chapters = chapterBreaks !== false
  const flowBudget = budget(
    typeset.lineSpacing,
    !spread
      ? 'single'
      : vertical || interlinear
        ? 'other-spread'
        : 'horizontal-spread',
  )
  const spans = useMemo((): FlowSpan[] | undefined => {
    if (!edition || !firsts) return undefined
    if (!pagedPref) {
      const figuresTo = edition.figures?.length ?? 0
      return [{ from: 0, to: edition.blocks.length, figuresFrom: 0, figuresTo }]
    }
    return flowSpans(
      edition,
      chapters,
      flowBudget,
      under && ((i) => underUnits(under, firsts, i)),
    )
  }, [edition, firsts, pagedPref, under, chapters, flowBudget])
  // Each flow's figures by the block each is set before, those that end it
  // under its `to`: worked out once a cut, so a block is handed the same
  // figures from one drawing to the next and is not drawn again.
  const flowFigures = useMemo(
    () =>
      edition &&
      spans?.map(({ figuresFrom, figuresTo }) =>
        figuresBefore(edition.figures?.slice(figuresFrom, figuresTo)),
      ),
    [edition, spans],
  )
  // A translation tapped open is closed again by a new edition or layout.
  // biome-ignore lint/correctness/useExhaustiveDependencies: what resets it, not what it reads
  useEffect(() => {
    setRevealed(new Set())
  }, [shownEdition, mode, hideTranslation])
  // A panel whose note went, by an undo or another device's edit, closes,
  // and pinning ends with the comparison it picks from.
  useEffect(() => {
    if (panel === 'note' && !notes.notes.some((n) => n.id === openNote)) {
      setPanel(undefined)
    }
  }, [panel, notes.notes, openNote])
  useEffect(() => {
    if (!pinnable) setPinning(undefined)
  }, [pinnable])
  useEffect(() => {
    if (!comparing) setPaired(undefined)
    // Compared, no peek is drawn, and one kept unseen would take Escape.
    else setPeek(undefined)
  }, [comparing])

  const shownNotes = useMemo(
    () =>
      book && shownEdition
        ? notesOn(book, shownEdition, notes.notes)
        : undefined,
    [book, shownEdition, notes.notes],
  )
  useEffect(() => () => stopReading.current?.(), [])

  // The translations tapped open, by the block they are in. Worked out apart
  // from `paragraphs`, which a sentence read aloud or a peek rebuilds, so a
  // block with one open keeps the same set and is not drawn again.
  const revealedIn = useMemo(() => {
    const by = new Map<number, ReadonlySet<number>>()
    if (!firsts || !under || !hideTranslation) return by
    for (const n of revealed) {
      const at = firsts.findLastIndex((first) => first <= n)
      by.set(at, new Set([...(by.get(at) ?? []), n]))
    }
    return by
  }, [firsts, under, hideTranslation, revealed])

  const paragraphs = useMemo(() => {
    const litSentence = speaking ?? peek?.sentence
    if (!edition || !firsts || !spans || !flowFigures) return undefined
    // Each block is handed only its own share of what is lit, found, peeked
    // and revealed, so the blocks it leaves alone keep their props and are not
    // drawn again.
    const drawn = (block: Block, i: number, figures: Map<number, Figure[]>) => {
      const first = firsts[i]
      const holds = (n: number | undefined) =>
        n !== undefined && n >= first && n < firsts[i + 1]
      const found =
        foundDrawn?.edition === editionKey && foundDrawn.block === i
          ? foundDrawn
          : undefined
      const peekedHere = peeked?.block === i ? peeked : undefined
      return (
        <BookBlock
          key={i}
          index={i}
          block={block}
          first={first}
          figures={figures.get(i)}
          notes={shownNotes?.get(i) ?? NO_NOTES}
          lit={(lit && i >= lit[0] && i < lit[1]) || false}
          litSentence={holds(litSentence) ? litSentence : undefined}
          foundStart={found?.start}
          foundEnd={found?.end}
          peeked={peekedHere}
          peekSentence={peekedHere && peek?.sentence}
          under={under}
          hideTranslation={hideTranslation}
          revealed={revealedIn.get(i) ?? NONE_REVEALED}
          work={work}
          edition={editionKey}
          imageVersion={edition.image_version}
          furigana={furigana}
          vertical={vertical}
        />
      )
    }
    return spans.map((span, k) => (
      <div
        key={`${span.from}:${span.figuresFrom}`}
        className="book-flow"
        data-flow={k}
      >
        {edition.blocks
          .slice(span.from, span.to)
          .map((block, j) => drawn(block, span.from + j, flowFigures[k]))}
        <Figures
          figures={flowFigures[k].get(span.to)}
          work={work}
          edition={editionKey}
          imageVersion={edition.image_version}
        />
      </div>
    ))
  }, [
    edition,
    editionKey,
    work,
    furigana,
    firsts,
    spans,
    flowFigures,
    lit,
    peek,
    peeked,
    shownNotes,
    under,
    hideTranslation,
    revealedIn,
    speaking,
    foundDrawn,
    vertical,
  ])
  // Compared, the rows, and where each flow of them starts: cut as the
  // paragraphs are, a row whole, at the row opening a file of the edition read.
  const rowFlows = useMemo(() => {
    if (!book || !shownEdition || !comparing) return undefined
    const rows = columns(book, columnKeys)
    if (!pagedPref) return { rows, starts: [0] }
    // Each column's blocks' costs with the figures set before each, and last
    // the figures after its last block.
    const costs = columnKeys.map((key) => {
      const { blocks, figures = [] } = book.editions[key]
      const cost = [...blocks.map(blockUnits), 0]
      for (const figure of figures) cost[figure.before] += FIGURE_UNITS
      return cost
    })
    const rowUnits = (row: number) =>
      rows[row].reduce((sum, [from, to], column) => {
        const cost = costs[column]
        // The figures after a column's last block are drawn by the row
        // holding that block.
        const end = to === cost.length - 1 && from < to ? cost[to] : 0
        return cost.slice(from, to).reduce((a, b) => a + b, sum + end)
      }, 0)
    const starts = rowStarts(
      rows,
      book.editions[shownEdition],
      rowUnits,
      chapters,
      flowBudget,
    )
    return { rows, starts }
  }, [
    book,
    shownEdition,
    comparing,
    columnKeys,
    pagedPref,
    chapters,
    flowBudget,
  ])
  const compared = useMemo(() => {
    if (!book || !shownEdition || !rowFlows) return undefined
    const pinned =
      columnKeys.length === 2
        ? pinnedBlocks(book, columnKeys[0], columnKeys[1])
        : new Set()
    // A sentence picked in any column lights it and what each other column
    // has for it: found once a column, being read off every link to it.
    const litIn = (key: string): [number, number] | undefined =>
      paired === undefined
        ? undefined
        : paired.edition === key
          ? [paired.sentence, paired.sentence + 1]
          : sentenceSpan(book, paired.edition, key, paired.sentence)
    const litOf = Object.fromEntries(columnKeys.map((key) => [key, litIn(key)]))
    const figuresOf = Object.fromEntries(
      columnKeys.map((key) => [key, figuresBefore(book.editions[key].figures)]),
    )
    // Once a column, not once a cell: a cell holds a row's few blocks, and
    // numbering the whole edition's sentences for each would cost the rows
    // times the blocks.
    const firstsOf = Object.fromEntries(
      columnKeys.map((key) => [key, firstSentences(book.editions[key].blocks)]),
    )
    const cell = (
      key: string,
      column: number,
      [from, to]: [number, number],
    ) => {
      const blocks = book.editions[key].blocks
      const imageVersion = book.editions[key].image_version
      const first = firstsOf[key]
      const figures = figuresOf[key]
      // The first two columns are the two a pin joins.
      const side = column === 0 ? 'left' : column === 1 ? 'right' : `c${column}`
      return (
        <div
          key={key}
          className="book-cell"
          data-column={key}
          lang={book.editions[key].language ?? undefined}
        >
          {blocks.slice(from, to).map((block, i) => {
            const Block = block.heading ? 'h2' : 'p'
            return (
              <Fragment key={i}>
                <Figures
                  figures={figures.get(from + i)}
                  work={work}
                  edition={key}
                  imageVersion={imageVersion}
                />
                <Block
                  data-pick={`${side}:${from + i}`}
                  data-line={block.line ?? undefined}
                >
                  <Sentences
                    block={block}
                    first={first[from + i]}
                    highlights={[]}
                    work={work}
                    edition={key}
                    imageVersion={imageVersion}
                    furigana={furigana}
                    lit={litOf[key]}
                    found={
                      foundDrawn?.edition === key &&
                      foundDrawn.block === from + i
                        ? [foundDrawn.start, foundDrawn.end]
                        : undefined
                    }
                  />
                </Block>
              </Fragment>
            )
          })}
          {/* Drawn by the row holding the last block, not an empty one after. */}
          {to === blocks.length && from < to && (
            <Figures
              figures={figures.get(to)}
              work={work}
              edition={key}
              imageVersion={imageVersion}
            />
          )}
        </div>
      )
    }
    const { rows, starts } = rowFlows
    return starts.map((start, k) => (
      <div key={rowKey(rows[start])} className="book-flow" data-flow={k}>
        {rows.slice(start, starts[k + 1]).map((row) => (
          <div
            key={rowKey(row)}
            className="book-row"
            data-block={row[0][0]}
            data-pinned={
              (row[0][1] > row[0][0] && pinned.has(row[0][0])) || undefined
            }
          >
            {columnKeys.map((key, column) => cell(key, column, row[column]))}
          </div>
        ))}
      </div>
    ))
  }, [
    book,
    shownEdition,
    rowFlows,
    columnKeys,
    paired,
    work,
    furigana,
    foundDrawn,
  ])

  // The word a tap looked up stays lit for as long as the look-up's panel is
  // open, and only in the edition asked in, whose offsets its range is in.
  // The selection lights it too (`light`), but that is the reader's: a press
  // in the panel takes it there. So the word is marked on its own as well,
  // and again as the paragraphs are drawn again, since a range marked ends
  // with the text node it was in.
  const litWord = useMemo(() => {
    if (panel !== 'lookup' || !lookingUp?.tap) return undefined
    if (lookingUp.edition !== editionKey) return undefined
    const range = lightRange(lookingUp, nameLength, nameStart)
    return range.start < range.end
      ? { block: lookingUp.block, range }
      : undefined
  }, [panel, lookingUp, editionKey, nameLength, nameStart])
  // biome-ignore lint/correctness/useExhaustiveDependencies: the paragraphs drawn again are a trigger and not a read: their text nodes can be new ones.
  useEffect(() => {
    if (!litWord) return
    markLookedUp(rangeIn(text.current, litWord.block, litWord.range))
    return () => markLookedUp(undefined)
  }, [litWord, paragraphs])
  // While the look-up shows a character's card, the other places the text on
  // screen names that character are marked: the first card's, where the
  // cards say who is meant. Not the word lit, and only in the edition asked
  // in, whose names the card's are.
  const mentioned = useMemo(() => {
    if (panel !== 'lookup' || lookingUp?.edition !== editionKey) {
      return undefined
    }
    const names = cardsDrawn && mentionPattern(cardsDrawn)
    return names && { names, lit: litWord }
  }, [panel, cardsDrawn, lookingUp?.edition, editionKey, litWord])
  // Marked again as the reader scrolls or turns the page, since only the
  // blocks near the screen are searched, and as the paragraphs are drawn
  // again, since a range marked ends with the text node it was in.
  // biome-ignore lint/correctness/useExhaustiveDependencies: the paragraphs drawn again are a trigger and not a read: their text nodes can be new ones.
  useEffect(() => {
    const host = text.current
    if (!host || !mentioned || !edition || comparing) return
    let frame = 0
    let marked: string | undefined
    const mark = () => {
      frame = 0
      const near = blocksNear(host)
      // A scroll that brings no new block near has nothing new to mark.
      const span = `${near[0]?.dataset.block}-${near.at(-1)?.dataset.block}`
      if (span === marked) return
      marked = span
      markMentions(
        mentionRanges(near, edition.blocks, mentioned.names, mentioned.lit),
      )
    }
    mark()
    const onScroll = () => {
      frame ||= window.requestAnimationFrame(mark)
    }
    host.addEventListener('scroll', onScroll, { passive: true })
    return () => {
      host.removeEventListener('scroll', onScroll)
      window.cancelAnimationFrame(frame)
      markMentions([])
    }
  }, [mentioned, edition, comparing, paragraphs])

  // The work detail supplies both the series link and the neighbor lookup.
  // This read runs beside opening the book: an unanswered or failed request
  // leaves the chrome without a series link. Keep it distinct from a work
  // filed in no series, which the route must hear about (O431). The staged
  // reader can receive the answer, but only the active reader owns the route.
  const [detailAnswer, setDetailAnswer] = useState<{
    work: string
    detail: WorkDetail | null
  }>()
  const currentDetail =
    detailAnswer?.work === work ? detailAnswer.detail : undefined
  const detail = currentDetail ?? undefined
  const detailRef = useRef(detail)
  detailRef.current = detail
  const series = detail?.series
  const onSeriesRef = useRef(onSeries)
  onSeriesRef.current = onSeries
  useEffect(() => {
    let live = true
    void workDetail(work).then(
      (detail) => {
        if (live) setDetailAnswer({ work, detail })
      },
      (err: unknown) => {
        if (live) setDetailAnswer({ work, detail: null })
        if (!(err instanceof Unauthenticated)) console.error(err)
      },
    )
    return () => {
      live = false
    }
  }, [work])
  useEffect(() => {
    if (!staged && series !== undefined) onSeriesRef.current?.(series)
  }, [series, staged])

  const openingBook = useRef<{
    work: string
    live: boolean
    book?: Promise<Book>
  } | null>(null)
  useLayoutEffect(() => {
    // Keep the promise through StrictMode's effect replay. Mark a real
    // departure at commit, even if the claimed bytes are now being parsed.
    const opening =
      openingBook.current?.work === work
        ? openingBook.current
        : { work, live: true }
    openingBook.current = opening
    opening.live = true
    return () => {
      opening.live = false
    }
  }, [work])

  const saveRef = useRef<
    ReturnType<typeof debounce<[StoredProgress]>> | undefined
  >(undefined)
  const cancelObservation = useCallback(() => {
    cancelAnimationFrame(observationFrame.current)
    readingMove.current = undefined
    wheelScroll.current = undefined
  }, [])
  const settleScroll = useConstant(() => (fromScrollEnd = false) => {
    if (scrollSettleTimerRef.current !== undefined) {
      clearTimeout(scrollSettleTimerRef.current)
      scrollSettleTimerRef.current = undefined
    }
    const host = text.current
    if (
      !fromScrollEnd &&
      host &&
      activeSlideTarget(host) !== undefined &&
      Date.now() < slideWaitUntilRef.current
    ) {
      scrollSettleTimerRef.current = setTimeout(
        () => settleScroll(false),
        SCROLL_SETTLE_MS,
      )
      return
    }
    scrollingNowRef.current = false
    ignoreScrollForBannerRef.current = false
    slideWaitUntilRef.current = 0
  })
  const noteScrolling = useConstant(() => () => {
    scrollingNowRef.current = true
    if (scrollSettleTimerRef.current !== undefined) {
      clearTimeout(scrollSettleTimerRef.current)
    }
    scrollSettleTimerRef.current = setTimeout(
      () => settleScroll(false),
      SCROLL_SETTLE_MS,
    )
  })
  const carriedEdition = handoff?.carriedEdition
  const startEdition = handoff?.startEdition
  const endsOnOpening = handoff?.landAtEnd === true
  useEffect(() => {
    const opening = openingBook.current
    if (!opening || opening.work !== work) return
    let live = true
    // The place is read after every progress save still out, within the same
    // bound, for the reason `App.tsx`'s `STARTUP_PORTS` gives: a book left
    // and reopened at once flushed its place as it left.
    const progressRead = progressSavedWithin(OPENING_SAVE_WAIT_MS)
      .then(() => getProgressState(work))
      .then(
        (
          state,
        ): {
          positions: ServerPosition[]
          cleared?: string
          failed: boolean
          authError?: Unauthenticated
        } => ({
          positions: state.positions,
          ...(state.cleared !== undefined ? { cleared: state.cleared } : {}),
          failed: false,
        }),
        (
          err: unknown,
        ): {
          positions: ServerPosition[]
          cleared?: string
          failed: boolean
          authError?: Unauthenticated
        } =>
          err instanceof Unauthenticated
            ? { positions: [], failed: true, authError: err }
            : { positions: [], failed: true },
      )
    opening.book ??= openBook(work, () => opening.live)
    Promise.all([opening.book, progressRead])
      .then(async ([loaded, read]) => {
        if (!live) return
        if (read.authError) throw read.authError
        const { positions, cleared, failed: progressFailed } = read
        const asked =
          startEdition !== undefined &&
          Object.hasOwn(loaded.editions, startEdition)
            ? startEdition
            : undefined
        const resumeAt = resumeIndex(positions, asked)
        const saved: ServerPosition | undefined = positions[resumeAt]
        const resumed = saved && Object.hasOwn(loaded.editions, saved.edition)
        const carried =
          carriedEdition && Object.hasOwn(loaded.editions, carriedEdition)
            ? carriedEdition
            : undefined
        const key = asked ?? carried ?? (resumed ? saved.edition : loaded.hub)
        // Only for pages, where each font that lands later has Firefox lay
        // every page out again (O1075).
        const opens = openingLayout.current
        if (opens.paged) {
          await fontsReady(openingRequests(loaded, key, opens))
          if (!live) return
        }
        const edition = loaded.editions[key]
        const last = Math.max(0, (edition?.blocks.length ?? 1) - 1)
        setBook(loaded)
        // A saved block past the end is one a shorter copy of the book, read
        // again since, no longer has; its last block is the nearest. A book
        // opened afresh starts at its first figure where one is set before
        // its first block, as a cover is: placed by that block, it would open
        // on the block's own page or line, past the cover. A work with no
        // book edition has no hub edition, and says so once it is drawn.
        const leading =
          edition?.figures?.filter((figure) => figure.before === 0).length ?? 0
        const sameEdition = resumed && saved.edition === key
        const opening: Place = endsOnOpening
          ? { edition: key, block: last }
          : resumed
            ? {
                edition: key,
                block: Math.max(
                  0,
                  Math.min(
                    sameEdition
                      ? saved.slot
                      : counterpart(loaded, saved.edition, key, saved.slot),
                    last,
                  ),
                ),
                saved: true,
              }
            : {
                edition: key,
                block: 0,
                figure: leading > 0 ? -leading : undefined,
              }
        saveRef.current?.flush()
        saveSessionRef.current?.dispose()
        const posSession = new PositionSaveSession()
        const mappedSpan =
          !sameEdition && resumed
            ? span(loaded, saved.edition, key, saved.slot)
            : undefined
        const landedAtStored =
          !endsOnOpening &&
          resumed &&
          (sameEdition
            ? opening.block === saved.slot
            : mappedSpan !== undefined &&
              mappedSpan[1] > mappedSpan[0] &&
              opening.block >= mappedSpan[0] &&
              opening.block < mappedSpan[1])
        // Compared, the row opened at draws every column's blocks, so a place
        // in one of them is seen as the book opens.
        const layout = openingLayout.current
        const compared =
          layout.mode === 'compare'
            ? comparedKeys(loaded, key, layout.others)
            : []
        const row =
          compared.length > 1
            ? columns(loaded, compared).find(
                ([[start, end]]) =>
                  start <= opening.block && opening.block < end,
              )
            : undefined
        const isOnScreen = (p: ServerPosition): boolean => {
          if (p.edition === opening.edition) return p.slot === opening.block
          const beside = row?.[compared.indexOf(p.edition)]
          return (
            beside !== undefined && beside[0] <= p.slot && p.slot < beside[1]
          )
        }
        if (positions.length === 0) {
          posSession.seed(positions, { kind: 'none' }, cleared)
        } else if (landedAtStored) {
          posSession.seed(
            positions,
            { kind: 'atIndex', index: resumeAt, isOnScreen },
            cleared,
          )
        } else {
          posSession.seed(
            positions,
            { kind: 'onScreenOnly', isOnScreen },
            cleared,
          )
        }
        saveSessionRef.current = posSession
        clearConflictBanner()
        // With none resumed, the newest: a finish it holds in another edition
        // is not sent again as the reader goes on from there to the next
        // volume.
        savedPosition.current = saved ?? positions[0]
        landAtEnd.current = endsOnOpening
        restoreEnd.current =
          sameEdition &&
          saved.end?.kind === 'epub' &&
          saved.end.revision === edition?.progress_revision
            ? saved
            : undefined
        freshPlace.current =
          !input.current.staged &&
          !endsOnOpening &&
          !progressFailed &&
          positions.length === 0
            ? opening
            : undefined
        setPlace(opening)
      })
      .catch((why: unknown) => {
        if (!live || why instanceof Unauthenticated) return
        setFailed(String(why))
      })
    return () => {
      live = false
    }
  }, [work, carriedEdition, startEdition, endsOnOpening, clearConflictBanner])

  const sendCheckedBookProgressRef = useRef<
    (
      targetWork: string,
      position: StoredProgress,
      opts?: {
        afterPending?: boolean
        bypassBanner?: boolean
        isRetry?: boolean
        resendCount?: number
      },
    ) => Promise<void>
  >(async () => undefined)
  const save = useMemo(
    () =>
      debounce((position: StoredProgress) => {
        if (input.current.staged || conflictBannerRef.current) return
        void sendCheckedBookProgressRef.current(work, position)
      }, SAVE_AFTER_MS),
    [work],
  )
  saveRef.current = save
  const isBookPositionOnScreen = useConstant(
    () =>
      (p: ServerPosition): boolean => {
        const currentPlace = placeRef.current
        const currentEdition = editionRef.current
        const host = text.current
        if (
          !currentPlace ||
          !currentEdition ||
          p.edition !== currentPlace.edition
        ) {
          return false
        }
        const last = Math.max(0, currentEdition.blocks.length - 1)
        if (p.end !== undefined) {
          const rev = currentEdition.progress_revision
          return (
            host !== null &&
            !!rev &&
            p.end.kind === 'epub' &&
            p.end.revision === rev &&
            bookEndView(host, currentPlace.edition) === 'shown'
          )
        }
        const currentSlot = host
          ? Math.min(resumeBlock(host), last)
          : currentPlace.block
        return (
          p.slot === currentSlot ||
          (host !== null &&
            (shows(host, { block: p.slot, at: 0 }) ||
              matchShows(host, { block: p.slot, start: 0 })))
        )
      },
  )
  const sendCheckedBookProgress = useConstant(
    () =>
      async (
        targetWork: string,
        position: StoredProgress,
        opts: {
          afterPending?: boolean
          bypassBanner?: boolean
          isRetry?: boolean
          resendCount?: number
        } = {},
      ): Promise<void> => {
        const saveSession = saveSessionRef.current
        if (!saveSession?.active) return
        if (conflictBannerRef.current && !opts.bypassBanner) return
        if (opts.isRetry && !drawn.current) return
        const isFinish = position.end !== undefined
        const clearUnconfirmedFinish = () => {
          if (
            isFinish &&
            savedPosition.current?.edition === position.edition &&
            savedPosition.current.end !== undefined
          ) {
            savedPosition.current = undefined
          }
        }
        savedPosition.current = position
        const prepared = saveSession.beginSave(position.edition, {
          isFinish,
          isRetry: opts.isRetry,
        })
        const body: PutProgressBody = {
          ...position,
          save: prepared.wire.save,
          ...(prepared.wire.knew !== undefined
            ? { knew: prepared.wire.knew }
            : {}),
          ...(prepared.wire.knew_clear !== undefined
            ? { knew_clear: prepared.wire.knew_clear }
            : {}),
        }
        try {
          const result = opts.afterPending
            ? await putProgress(targetWork, body, { afterPending: true })
            : await putProgress(targetWork, body)
          if (!saveSession.active || !drawn.current) return
          if (result.kind === 'saved') {
            saveSession.onSaved(prepared)
            return
          }
          const conflict = saveSession.onConflict(
            prepared,
            result.positions,
            isBookPositionOnScreen,
            result.cleared,
          )
          switch (conflict.kind) {
            case 'ignore':
              return
            case 'drop':
              clearUnconfirmedFinish()
              return
            case 'acceptOnScreen':
              clearUnconfirmedFinish()
              if (conflict.position.edition === placeRef.current?.edition) {
                const accepted: StoredProgress = {
                  edition: conflict.position.edition,
                  slot: conflict.position.slot,
                  ...(conflict.position.end !== undefined
                    ? { end: conflict.position.end }
                    : {}),
                }
                savedPosition.current = accepted
                if (
                  conflict.position.end?.kind === 'epub' &&
                  conflict.position.end.revision ===
                    editionRef.current?.progress_revision
                ) {
                  restoreEnd.current = accepted
                }
              }
              return
            case 'resend': {
              const resendCount = opts.resendCount ?? 0
              if (resendCount >= MAX_CONFLICT_RESENDS) {
                clearUnconfirmedFinish()
                return
              }
              await sendCheckedBookProgress(targetWork, position, {
                afterPending: opts.afterPending,
                bypassBanner: opts.bypassBanner,
                isRetry: true,
                resendCount: resendCount + 1,
              })
              return
            }
            case 'offer': {
              cancelObservation()
              saveRef.current?.cancel()
              clearUnconfirmedFinish()
              const currentBook = bookRef.current
              if (!currentBook) return
              const { offered, answer, cleared } = conflict
              const offeredEdition = Object.hasOwn(
                currentBook.editions,
                offered.edition,
              )
                ? currentBook.editions[offered.edition]
                : undefined
              const detailEdition = detailRef.current?.editions?.find(
                (e) => e.key === offered.edition,
              )
              const editionLabel =
                offeredEdition?.label.trim() ||
                detailEdition?.label.trim() ||
                offered.edition
              let copy: ConflictOfferCopy
              if (offered.end !== undefined) {
                copy = { kind: 'finished' }
              } else if (!offeredEdition) {
                copy = { kind: 'other-edition', editionLabel }
              } else {
                const blocks = offeredEdition.blocks
                const at = starts(blocks)
                const clamped = Math.max(
                  0,
                  Math.min(offered.slot, Math.max(0, blocks.length - 1)),
                )
                const percent = Math.round(through(at, clamped) * 100)
                copy = {
                  kind: 'book-percent',
                  percent,
                  ...(offered.edition !== placeRef.current?.edition
                    ? { editionLabel }
                    : {}),
                }
              }
              const existing = conflictBannerRef.current
              if (
                existing &&
                existing.offered.edition === offered.edition &&
                existing.offered.save === offered.save &&
                existing.offered.slot === offered.slot &&
                (existing.offered.end !== undefined) ===
                  (offered.end !== undefined)
              ) {
                const nextState: ConflictBannerState = {
                  ...existing,
                  offered,
                  answer,
                  cleared,
                  refusedEdition: prepared.edition,
                  saveSession,
                }
                conflictBannerRef.current = nextState
                setConflictBanner(nextState)
                saveSession.markOfferDrawn(
                  offered,
                  answer,
                  prepared.edition,
                  cleared,
                )
                return
              }
              const host = text.current
              const activeSlide =
                host !== null && activeSlideTarget(host) !== undefined
              ignoreScrollForBannerRef.current =
                scrollingNowRef.current || activeSlide
              if (ignoreScrollForBannerRef.current) {
                if (activeSlide) {
                  slideWaitUntilRef.current = Date.now() + SLIDE_BANNER_WAIT_MS
                }
                if (scrollSettleTimerRef.current !== undefined) {
                  clearTimeout(scrollSettleTimerRef.current)
                }
                scrollSettleTimerRef.current = setTimeout(
                  () => settleScroll(false),
                  SCROLL_SETTLE_MS,
                )
              }
              const nextState: ConflictBannerState = {
                key: ++bannerKeyRef.current,
                copy,
                offered,
                answer,
                cleared,
                refusedEdition: prepared.edition,
                saveSession,
              }
              conflictBannerRef.current = nextState
              setConflictBanner(nextState)
            }
          }
        } catch (err: unknown) {
          if (!saveSession.active || !drawn.current) return
          saveSession.onError(prepared)
          clearUnconfirmedFinish()
          if (!(err instanceof Unauthenticated)) console.error(err)
        }
      },
  )
  sendCheckedBookProgressRef.current = sendCheckedBookProgress
  useEffect(() => {
    if (staged) return
    const hide = () => {
      if (document.visibilityState === 'hidden') save.flush()
    }
    document.addEventListener('visibilitychange', hide)
    window.addEventListener('pagehide', save.flush)
    return () => {
      document.removeEventListener('visibilitychange', hide)
      window.removeEventListener('pagehide', save.flush)
      cancelObservation()
      save.flush()
    }
  }, [save, cancelObservation, staged])

  // Dispose only after the unmount-flush effect above so closing flushes run
  // with the session still active before any late 409 is dropped.
  useEffect(() => {
    const activeWork = work
    return () => {
      if (!activeWork) return
      saveSessionRef.current?.dispose()
      saveSessionRef.current = undefined
      conflictBannerRef.current = undefined
    }
  }, [work])

  const observe = useCallback(
    (move: ReadingMove) => {
      if (input.current.staged || conflictBannerRef.current) return
      cancelAnimationFrame(observationFrame.current)
      observationFrame.current = requestAnimationFrame(() => {
        const { view, fresh } = move
        const { host, edition, revision, lastBlock } = view
        if (
          conflictBannerRef.current ||
          readingMove.current !== move ||
          progressView.current !== view ||
          host !== text.current ||
          !host.isConnected ||
          host.dataset.edition !== edition
        ) {
          return
        }
        const result = revision ? bookEndView(host, edition) : 'away'
        move.end = result
        const end =
          result === 'shown' && revision
            ? ({ kind: 'epub', revision } as const)
            : undefined
        const held = savedPosition.current
        if (
          lastBlock < 0 ||
          (!end &&
            (fresh ||
              (result !== 'away' &&
                held?.edition === edition &&
                held.end?.kind === 'epub' &&
                held.end.revision === revision)))
        ) {
          return
        }
        const slot = Math.min(resumeBlock(host), lastBlock)
        if (move.saved?.slot === slot && move.saved.end === undefined && !end)
          return
        const position = { edition, slot, ...(end && { end }) }
        move.saved = position
        readingPosition.current = position
        save(position)
      })
    },
    [save],
  )
  const observeMove = useCallback(
    (fresh = false) => {
      const view = progressView.current
      if (!view) return
      const move: ReadingMove = { view, fresh }
      readingMove.current = move
      observe(move)
    },
    [observe],
  )
  const beginReadingMove = useCallback(() => {
    cancelObservation()
    save.cancel()
    restoreEnd.current = undefined
    landAtEnd.current = false
    readingPosition.current = undefined
  }, [cancelObservation, save])
  const boundaryDisabled =
    !interactive ||
    !!(figure || footnote || pinning || selected || peek || panel)
  const scrollBoundaryMode = !pagedPref || comparing
  // A paged comparison still lays its columns out along a horizontal rail.
  const scrollAxis = vertical ? 'left' : pagedPref ? 'right' : 'down'
  const boundary = useVolumeBoundary({
    work,
    kind: 'book',
    detail: currentDetail,
    activeEditionKey: place?.edition,
    staged,
    disabled: boundaryDisabled,
    narrow,
    onConfirm: confirmVolume,
    canConfirmArmed: (direction, armedBy) => {
      const host = text.current
      return (
        !scrollBoundaryMode ||
        (!!host && atScrollBoundary(host, direction, scrollAxis, armedBy))
      )
    },
  })
  const deferEdgeSave = !!onVolumeTransition && boundary.hasNext !== false
  function confirmVolume(
    direction: VolumeBoundaryDirection,
    hint: AdjacentVolumeHint,
  ) {
    if (!input.current.interactive || !onVolumeTransition || !place || !edition)
      return
    const host = text.current
    const key = place.edition
    const revision = edition.progress_revision
    const lastBlock = edition.blocks.length - 1
    const completion: StoredProgress | undefined =
      direction === 'next' &&
      revision &&
      lastBlock >= 0 &&
      host?.dataset.edition === key &&
      bookEndView(host, key) === 'shown'
        ? {
            edition: key,
            slot: Math.min(resumeBlock(host), lastBlock),
            end: { kind: 'epub', revision },
          }
        : undefined
    let committed = false
    onVolumeTransition({
      direction,
      hint,
      bottomClearance: bottomChromeClearance(
        text.current?.closest('.book-reader'),
      ),
      commitOutgoing() {
        if (committed) return
        committed = true
        const hadBanner = conflictBannerRef.current !== undefined
        clearConflictBanner()
        cancelObservation()
        save.flush()
        notes.flush()
        const previous = savedPosition.current
        if (
          !completion ||
          (!hadBanner &&
            previous?.edition === key &&
            previous.end?.kind === 'epub' &&
            previous.end.revision === revision)
        ) {
          saveSessionRef.current?.dispose()
          return
        }
        savedPosition.current = completion
        void sendCheckedBookProgressRef.current(work, completion, {
          afterPending: true,
          bypassBanner: true,
        })
        saveSessionRef.current?.dispose()
      },
    })
  }

  const { attempt, disarm } = boundary
  const revalidatePagedBoundary = useEffectEvent((host: HTMLElement) => {
    if (
      flowOf(host).paged &&
      boundary.bannerState.kind !== 'hidden' &&
      leftBoundary(boundary.bannerState, pagedTurnEdges(host))
    )
      disarm()
  })
  useScrollBoundary(
    text,
    !staged && scrollBoundaryMode && edition ? place?.edition : undefined,
    boundaryDisabled,
    (direction, { interaction, anchor }) =>
      attempt(direction, interaction, anchor),
    (edge) => {
      if (leftBoundary(boundary.bannerState, edge)) disarm()
    },
    scrollAxis,
    boundary.bannerState,
  )

  const savePlacing = useCallback(
    (at: Place) => {
      window.clearTimeout(tapWait.current)
      tapWait.current = undefined
      disarm()
      beginReadingMove()
      readingPlace.current = at
      setPlace(at)
    },
    [beginReadingMove, disarm],
  )

  // The page follows the sentence read aloud, turned only once it is off it.
  useEffect(() => {
    if (speaking === undefined || !edition || !firsts || !place) return
    const block = firsts.findLastIndex((first) => first <= speaking)
    const range = edition.blocks[block]?.sentences[speaking - firsts[block]]
    if (!range) return
    const at = { block, at: range[0] }
    if (place.block === at.block && place.at === at.at) return
    if (!matchShows(text.current, { block, start: range[0] })) {
      savePlacing({ edition: place.edition, ...at })
    }
  }, [speaking, edition, firsts, place, savePlacing])

  const turnReading = useCallback(
    (by: number, trigger?: BoundaryTrigger) => {
      if (!input.current.interactive) return
      const host = text.current
      const from = host
        ? { left: host.scrollLeft, top: host.scrollTop }
        : undefined
      const transition = animating ? pageTransition : 'instant'
      const outcome = turnWithResult(host, by, transition)
      if (outcome === 'moved') {
        clearConflictBanner()
        disarm()
        beginReadingMove()
        // A font or an image can restore the place before the scroll event
        // reports the turn, to the anchor and to the lookup's sight check.
        if (host && !scrolledTo(host, from)) {
          heldMatch.current = undefined
          movedOn.current = true
          if (!pagedPref || !shows(host, anchor.current)) {
            anchor.current = anchorOf(host)
          }
        }
        if (!host || !vertical || !awaitsSlideLanding(host)) {
          observeMove()
        }
      } else if (outcome === 'boundary') {
        if (trigger)
          attempt(
            by > 0 ? 'next' : 'previous',
            trigger.interaction,
            trigger.anchor,
          )
        if (by > 0 && !deferEdgeSave && !boundaryDisabled) {
          clearConflictBanner()
          restoreEnd.current = undefined
          landAtEnd.current = false
          observeMove()
        }
      }
    },
    [
      animating,
      attempt,
      beginReadingMove,
      boundaryDisabled,
      clearConflictBanner,
      deferEdgeSave,
      disarm,
      observeMove,
      pageTransition,
      pagedPref,
      vertical,
    ],
  )

  // A swap, the book's first draw, or the text laid out again scrolls to the
  // place, and the place is the anchor until the reader scrolls: scrolled, by
  // any amount; paged, off its page (`onScroll`, which tells the placing's own
  // scroll by `placedAt`). Scrolling by hand sets no `place`, so it never
  // fights the reader.
  const revision = edition?.progress_revision
  useLayoutEffect(() => {
    const host = text.current
    if (!place || !host) return
    // Each flow is sized to end on a page's end before anything is measured.
    sizeFlows(host)
    const previous = readingMove.current
    const view = { host, edition: place.edition, revision, lastBlock }
    if (progressView.current && !sameProgressView(progressView.current, view)) {
      save.cancel()
      readingPosition.current = undefined
    }
    progressView.current = view
    cancelObservation()
    // The anchor put back is the reader staying, and so is any place laid out
    // again (`Place.relaid`), though the anchor may have moved since it was
    // taken: a font that lands before the sight check's scroll is heard lays
    // the text out from the anchor as it stood before that scroll. A reader's
    // own move says so as it scrolls. Any other place is a move.
    if (
      !place.relaid &&
      (place.block !== anchor.current.block ||
        (place.at ?? 0) !== anchor.current.at)
    ) {
      movedOn.current = true
    }
    const held = heldMatch.current
    const own =
      held?.edition === place.edition &&
      held.block === place.block &&
      held.start === (place.at ?? 0)
    // Laid out again, the place can name another block than the match, as a
    // size step compared does in going back to the start of a row before it;
    // the reader has not moved, so the hold stays.
    if (!own && !place.relaid) heldMatch.current = undefined
    // A row's start can lie pages before the saved block's words, and a panel
    // and its closing go by those words, so the book opens on them too.
    const words = place.saved && keepsRead(host)
    const restore = restoreEnd.current
    const atEnd =
      landAtEnd.current ||
      (restore?.edition === place.edition &&
        restore.end?.kind === 'epub' &&
        restore.end.revision === revision)
    let restored = false
    placingSync.current = true
    try {
      restored =
        atEnd &&
        placeBookEnd(host, place.edition, { allowHidden: input.current.staged })
      if (!restored) {
        show(
          host,
          place.block,
          place.at,
          words ? { read: { block: place.block, at: 0 } } : place,
        )
      }
    } finally {
      placingSync.current = false
    }
    const at = place.at ?? 0
    anchor.current = restored
      ? anchorOf(host)
      : {
          block: place.block,
          at,
          figure: place.figure,
          into: place.into,
          // None at a match, held and named by this place, which a panel keeps in
          // view rather than the page's first character. None taken with `into`
          // either: that page was named by the row, and a character taken here
          // would name another once the panel closes. Nor at a figure set before
          // the block: compared, its row is placed from the start, and the words
          // share that page only until the figure loads and pushes them off, so
          // kept by them the reader would be taken past it.
          read:
            place.read ??
            (own || place.into !== undefined || (place.figure ?? 0) < 0
              ? undefined
              : readPlaced(host, { block: place.block, at })),
        }
    placedAt.current = { left: host.scrollLeft, top: host.scrollTop }
    progressRange.current = scrollRange(host)
    progressLeft.current = placedAt.current.left
    const block = restored ? topBlock(host) : place.block
    setTop(block)
    counted.current = { entries: layout?.entries ?? [], top: block }
    setPages(pagesOf(host, layout?.entries ?? [], block))
    revalidatePagedBoundary(host)
    if (place === readingPlace.current || place === freshPlace.current) {
      observeMove(place === freshPlace.current)
      readingPlace.current = undefined
      freshPlace.current = undefined
    } else if (
      previous &&
      place.settleAgain === previous &&
      sameProgressView(previous.view, view)
    ) {
      const move = { ...previous, view }
      readingMove.current = move
      observe(move)
    } else {
      const last = readingPosition.current
      if (
        !conflictBannerRef.current &&
        last?.edition === view.edition &&
        !last.end &&
        !place.temporary
      ) {
        // Keep an ordinary bookmark usable in the new layout after a read.
        // A rearrangement alone never creates or replaces end evidence.
        const slot = Math.min(resumeBlock(host), lastBlock)
        if (slot !== last.slot) {
          const next = { edition: view.edition, slot }
          readingPosition.current = next
          save(next)
        }
      }
    }
  }, [
    place,
    layout,
    revision,
    lastBlock,
    cancelObservation,
    observe,
    observeMove,
    save,
  ])

  // Sample after placement in the same commit, so the figures on the first
  // page or spread can be fetched eagerly before the browser draws. Read the
  // actual flow: a switch to paged can draw before showing the place again.
  // Staging also needs this in scroll mode: a hidden scrollport need not
  // start lazy loads and would wait forever for its visible figures.
  const [openingFigures, setOpeningFigures] = useState<ReadonlySet<string>>()
  useLayoutEffect(() => {
    const host = text.current
    if (!place || !host || staged || openingFigures || !flowOf(host).paged)
      return
    setOpeningFigures(new Set(figuresShown(host).values()))
  }, [place, staged, openingFigures])

  const toldReady = useRef(false)
  const settledStageImages = useRef(new WeakSet<HTMLImageElement>())
  const [stageImagePass, setStageImagePass] = useState(0)
  // biome-ignore lint/correctness/useExhaustiveDependencies: Placement and captured image events can change what the stage shows.
  useEffect(() => {
    const host = text.current
    if (!staged || !host || !place || !onReady || toldReady.current) return
    // Check after placement: an image can reflow the stage and bring another
    // figure into view. Fetch that figure even while the stage is hidden.
    const shown = figuresShown(host)
    if (
      [...shown.keys()].some(
        (image) => !image.complete && !settledStageImages.current.has(image),
      )
    ) {
      setOpeningFigures(new Set(shown.values()))
      return
    }
    toldReady.current = true
    onReady()
  }, [staged, place, layout, stageImagePass, onReady])

  // The text's settings as last asked for, ahead of the drawing that shows
  // them, so a size step can tell whether it changes the size at all.
  const typesetAsked = useRef<BookTextPrefs>(typeset)
  typesetAsked.current = typeset
  // A size step keeps the place and lays the book out again. One that changes
  // nothing, at the smallest or largest size, does neither: laying out again
  // costs the whole book's layout, and compared and paged the place kept can
  // fall on another page of a row taller than the screen.
  const resizeText = useCallback(
    (to: (prefs: BookTextPrefs) => BookTextPrefs) => {
      const asked = to(typesetAsked.current)
      if (asked.textSize === typesetAsked.current.textSize) return
      typesetAsked.current = asked
      const at = kept(text.current, anchor.current)
      setPlace((p) => p && { edition: p.edition, ...at, relaid: true })
      // Stepped from the size drawn, as `asked` was, not from one stored past
      // `LARGEST`.
      setPrefs((map) =>
        changeSlice(map, bookTextModule, (p) => to(drawnText(p))),
      )
    },
    [setPrefs],
  )

  // Laying a whole book out can hold the page for a second or more, in which
  // the browser draws nothing. So a change that does is first only asked for:
  // the controls show it, the text fades, and once that is drawn the text is
  // laid out.
  const [asked, setAsked] = useState<PrefsChange>()
  const askedPrefs = asked ? asked(prefs) : prefs
  const askedLayout = sliceFor(askedPrefs, bookLayoutModule)
  // A slider drawn on, or a click no pointer made, asks with none of `INPUTS`
  // before it, and is added to what is asked for already.
  const askLayout = useCallback(
    (to: PrefsChange) =>
      setAsked((before?: PrefsChange) =>
        before ? (map: Record<string, object>) => to(before(map)) : to,
      ),
    [],
  )
  useEffect(() => {
    if (!asked) return
    const layOut = () => {
      const at = kept(text.current, anchor.current)
      // Drawn at once, as `putBack` is: a page turned before React's next
      // render would be undone, the text put back to the anchor taken here.
      flushSync(() => {
        // The place goes with the change in one commit. Without it the reader
        // would be left wherever the old scroll offset now falls until the
        // layout effect that keeps the place, and drawn once more before the
        // frame.
        setPlace((p) => p && { edition: p.edition, ...at, relaid: true })
        setPrefs(asked)
        setAsked(undefined)
      })
    }
    // Any other input finds the text laid out: a page turned, a size stepped
    // or a setting reset before it would be undone by it, or undo it.
    for (const input of INPUTS) window.addEventListener(input, layOut, true)
    const cancel = afterDrawn(layOut)
    return () => {
      cancel()
      for (const input of INPUTS) {
        window.removeEventListener(input, layOut, true)
      }
    }
  }, [asked, setPrefs])

  // Paged, the wheel sets the text larger or smaller as it zooms a page in the
  // page reader, a step a notch, the notches of a smooth wheel added up. The
  // text is drawn only once the book has loaded, so that is when it listens.
  // A step lays the whole book out again, so after one the notches turned
  // before the next frame wait for it and are stepped together: a fast spin
  // lays the book out once a frame, not once a notch, while a lone notch
  // still steps at once.
  const loaded = layout !== undefined
  useEffect(() => {
    const host = text.current
    if (!loaded || !host || staged) return
    const onScrollEnd = () => settleScroll(true)
    host.addEventListener('scrollend', onScrollEnd)
    return () => {
      if (scrollSettleTimerRef.current !== undefined) {
        clearTimeout(scrollSettleTimerRef.current)
        scrollSettleTimerRef.current = undefined
      }
      host.removeEventListener('scrollend', onScrollEnd)
    }
  }, [loaded, staged, settleScroll])
  useEffect(() => {
    const host = text.current
    if (!host || !pagedPref || !loaded || !interactive) return
    let notches = 0
    let frame = 0
    const step = () => {
      const steps = Math.trunc(notches)
      if (steps === 0) return false
      notches -= steps
      // Drawn at once, as `putBack` is: a page turned before React's next
      // render would be undone, the text put back to the anchor taken here.
      flushSync(() => resizeText((p) => stepped(p, steps)))
      return true
    }
    const waitAFrame = () => {
      frame = requestAnimationFrame(() => {
        frame = 0
        if (step()) waitAFrame()
      })
    }
    const onWheel = (event: WheelEvent) => {
      if (comparing && !event.ctrlKey && isSidewaysWheel(event)) return
      event.preventDefault()
      notches += wheelNotches(event) * (event.deltaY < 0 ? 1 : -1)
      if (frame === 0 && step()) waitAFrame()
    }
    host.addEventListener('wheel', onWheel, { passive: false })
    return () => {
      host.removeEventListener('wheel', onWheel)
      cancelAnimationFrame(frame)
    }
  }, [pagedPref, loaded, interactive, comparing, resizeText])

  // Vertical and scrolled, the text runs on sideways, where a wheel turned
  // down would not take it, so turned down it scrolls on, leftward. A
  // sideways wheel or swipe already scrolls it, and a pinch is a zoom.
  const linePx = typeset.textSize * typeset.lineSpacing
  useEffect(() => {
    const host = text.current
    if (!host || pagedPref || !loaded || !interactive) return
    const wheelUnit = (event: WheelEvent) =>
      event.deltaMode === WheelEvent.DOM_DELTA_LINE
        ? linePx
        : event.deltaMode === WheelEvent.DOM_DELTA_PAGE
          ? host.clientWidth
          : 1
    const commitWheelMove = () => {
      noteScrolling()
      if (clearConflictAfterScroll()) return
      disarm()
      beginReadingMove()
      // The next scroll event can also include a font reflow. Release the
      // lookup's hold while the wheel's own movement can still be measured.
      heldMatch.current = undefined
      movedOn.current = true
      anchor.current = anchorOf(host)
      observeMove()
    }
    const onWheel = (event: WheelEvent) => {
      wheelScroll.current = undefined
      if (event.ctrlKey) return
      if (!vertical || Math.abs(event.deltaX) >= Math.abs(event.deltaY)) {
        if (!event.isTrusted) return
        // Keep the layout before the wheel's default action. Motion on that
        // layout distinguishes the wheel from an image's adjustment; in
        // vertical text it can also precede a font's arrival.
        const range = scrollRange(host)
        if (vertical || range !== progressRange.current) {
          const left = host.scrollLeft
          // The compositor can move the text before a noncancelable wheel
          // arrives. Read that move on the old layout before scroll reports it.
          const destination =
            vertical &&
            !event.cancelable &&
            document.fonts?.status === 'loading' &&
            range === progressRange.current &&
            readingMove.current?.view.host === host &&
            !scrolledTo(host, placedAt.current) &&
            !scrolledTo(host, sightScroll.current) &&
            (left - progressLeft.current) * event.deltaX > 0
              ? anchorOf(host)
              : undefined
          wheelScroll.current = {
            range,
            left,
            top: host.scrollTop,
            event,
            until: performance.now() + WHEEL_SCROLL_MS,
            destination,
          }
        }
        return
      }
      event.preventDefault()
      const edge = scrollEdges(host, 2, 'left')
      if (event.deltaY < 0 ? edge.atStart : edge.atEnd) {
        if (event.deltaY > 0 && !deferEdgeSave && !boundaryDisabled) {
          if (clearConflictAfterScroll()) return
          observeMove()
        }
        return
      }
      const left = host.scrollLeft
      addProgress(host, event.deltaY * wheelUnit(event))
      if (host.scrollLeft === left) return
      commitWheelMove()
    }
    // With a pending font, a native scroll can include both a layout
    // adjustment and wheel motion. Apply the sideways step while its motion
    // can be measured on one layout, after the text's handlers can cancel it.
    const wheelWhileLoading = (event: WheelEvent) => {
      if (
        wheelScroll.current?.event !== event ||
        !event.cancelable ||
        event.defaultPrevented ||
        document.fonts?.status !== 'loading'
      ) {
        return
      }
      const left = host.scrollLeft
      addProgress(host, -event.deltaX * wheelUnit(event))
      if (host.scrollLeft === left) return
      event.preventDefault()
      commitWheelMove()
    }
    host.addEventListener('wheel', onWheel, { passive: false })
    if (vertical) {
      window.addEventListener('wheel', wheelWhileLoading, { passive: false })
    }
    return () => {
      wheelScroll.current = undefined
      host.removeEventListener('wheel', onWheel)
      if (vertical) window.removeEventListener('wheel', wheelWhileLoading)
    }
  }, [
    vertical,
    pagedPref,
    loaded,
    interactive,
    linePx,
    beginReadingMove,
    observeMove,
    clearConflictAfterScroll,
    noteScrolling,
    deferEdgeSave,
    boundaryDisabled,
    disarm,
  ])

  // An image drawn once the text is laid out pushes what follows it on, so
  // paged the reader goes back to the anchor taken before it loaded
  // (`movesAnchor` says when). Not `kept`: measured now, the anchor may be
  // off the page the image moved it from. One after the anchor moves no page
  // but can add pages, so they are counted again, once a frame: a paged book
  // asks for each unsized figure as it opens, and each count lays the book
  // out. Going back counts them itself. Caught on the way down, since an
  // image's `load` does not bubble.
  useEffect(() => {
    const host = text.current
    if (!host || !loaded) return
    let frame = 0
    const recount = () => {
      frame = 0
      const { entries, top } = counted.current
      setPages(pagesOf(host, entries, top))
    }
    // Drawn within the event that asks for it. Left for React's next render,
    // a wheel or a page turn that came first would be undone, the text put
    // back to the anchor as it stood before that move.
    const putBack = (settleAgain?: ReadingMove, temporary?: boolean) => {
      const committed = placedBefore.current
      const held = anchor.current
      flushSync(() =>
        setPlace((p) => backTo(p, committed, held, settleAgain, temporary)),
      )
    }
    const keep = (event: Event) => {
      const image = event.target
      if (!(image instanceof HTMLImageElement)) return
      if (input.current.staged && !toldReady.current) {
        // A failed illustration still settles. Recheck after any replacement
        // of the place below has committed, rather than in the image event.
        settledStageImages.current.add(image)
        setStageImagePass((pass) => pass + 1)
      }
      // The flow the image is in can now run on to another page.
      sizeFlows(host)
      const move = readingMove.current
      // A figure `/book` sizes, the only one `Figures` gives both dimensions,
      // keeps its box as it loads, so its load moves nothing, and placing the
      // reader again would only race their next turn. Not its `error`:
      // WebKit draws a broken one at another size.
      const boxed =
        event.type === 'load' &&
        image.matches('[data-figure] img[width][height]')
      if (
        landAtEnd.current ||
        restoreEnd.current ||
        (!boxed && movesAnchor(host, anchor.current, image))
      ) {
        cancelAnimationFrame(observationFrame.current)
        putBack(move && awaitsEnd(move) ? move : undefined)
      } else {
        revalidatePagedBoundary(host)
        if (move && (!move.end || move.end === 'pending')) observe(move)
        if (!boxed && host.dataset.paged !== undefined) {
          frame ||= requestAnimationFrame(recount)
        }
      }
    }
    host.addEventListener('load', keep, true)
    host.addEventListener('error', keep, true)
    let cancelled = false
    const fonts = (event?: Event) => {
      // A late face can move the leading column in scrolled vertical text
      // and change where a flow ends in paged text.
      sizeFlows(host)
      nudgeScroll.current = nudgedFrom(host, placedAt.current, handSeen.current)
        ? { left: host.scrollLeft, top: host.scrollTop }
        : undefined
      const faces = event
        ? ((event as FontFaceSetLoadEvent).fontfaces ?? [])
        : null
      const activeFamily = getComputedStyle(host).fontFamily.toLowerCase()
      const paged = host.dataset.paged !== undefined
      const verticalScroll = !paged && host.dataset.vertical !== undefined
      const affectsReadingPlace =
        (paged || verticalScroll) &&
        (faces === null ||
          faces.some((face) =>
            activeFamily.includes(
              face.family.replace(/^["']|["']$/g, '').toLowerCase(),
            ),
          ))
      if (!landAtEnd.current && !restoreEnd.current && !affectsReadingPlace)
        return
      // The slide keeps its destination through reflow until its scroll lands.
      if (
        paged &&
        host.dataset.vertical !== undefined &&
        activeSlideTarget(host) !== undefined
      ) {
        return
      }
      const committed = placedBefore.current
      if (verticalScroll) {
        const range = scrollRange(host)
        const destination = wheelBeforeReflow(range, wheelScroll.current)
        if (destination && committed && !readingPlace.current) {
          if (clearConflictAfterScroll()) return
          savePlacing({ edition: committed.edition, ...destination })
          return
        }
        // Leave an unreported native wheel scroll to onScroll when its layout
        // still matches the wheel's baseline.
        if (followsWheel(host, range, wheelScroll.current)) return
        // Moved with its layout as last reported, by no scroll of the app's,
        // the text counts as scrolled by hand, its event still to come: a
        // touch in Safari moves it up to a frame before. The anchor is from
        // before the move, so the place is left to onScroll.
        if (
          range === progressRange.current &&
          host.scrollLeft !== progressLeft.current &&
          !scrolledTo(host, sightScroll.current)
        ) {
          return
        }
      }
      const move = readingMove.current
      // The turn's save goes with the place, or the page kept is not the one a
      // reader who leaves now comes back to.
      const retry = move && awaitsEnd(move) ? move : undefined
      // A passive font reflow still belongs to the lookup's narrower layout.
      // A reading move can leave the committed place in state after it scrolls.
      putBack(retry, committed?.temporary && !move)
    }
    document.fonts?.addEventListener('loadingdone', fonts)
    if (document.fonts?.status === 'loading') {
      void document.fonts.ready.then(() => {
        if (!cancelled) fonts()
      })
    }
    return () => {
      cancelled = true
      host.removeEventListener('load', keep, true)
      host.removeEventListener('error', keep, true)
      document.fonts?.removeEventListener('loadingdone', fonts)
      cancelAnimationFrame(frame)
    }
  }, [loaded, observe, savePlacing, clearConflictAfterScroll])

  // Vertical turned on or off, a layout, paging or two pages switched, or a
  // docked panel opened or closed where `book.css` sets the text in beside
  // one lays the text out afresh, so it goes back to the anchor taken before.
  // Not where a new place came with it, as a swap's, a setting's and the
  // two-pages key's kept anchor do: that is shown already. A panel's set-in
  // redraws the same boxes at another width, so of these it alone keeps the
  // anchor's `into`; the rest are placed `whole`. In the phone layout a panel
  // goes over the text, which is not laid out again, so nothing is placed.
  const setIn = docked && sidebarLayout()
  const setInBefore = useRef(setIn)
  const comparedColumns = comparing ? JSON.stringify(columnKeys) : undefined
  // biome-ignore lint/correctness/useExhaustiveDependencies: the layout's own keys are triggers, not reads: the text they set out is what is laid out again.
  useLayoutEffect(() => {
    const placed = placedBefore.current !== place
    const redrawn = setInBefore.current !== setIn
    placedBefore.current = place
    setInBefore.current = setIn
    if (placed) return
    const held = redrawn ? anchor.current : whole(anchor.current)
    const temporary = redrawn && panel === 'lookup'
    const retry = readingMove.current
    setPlace(
      (p) =>
        p && {
          edition: p.edition,
          ...held,
          temporary,
          settleAgain:
            !temporary && (redrawn || comparing) && retry && awaitsEnd(retry)
              ? retry
              : undefined,
          relaid: true,
        },
    )
  }, [place, vertical, mode, pagedPref, setIn, spread, comparedColumns])

  // What is drawn in the text can change with no new place, as a peek opened
  // or shut does, and so can the pages a flow takes, so each flow is sized
  // again after every drawing. Where that sizing moves what the reader sees,
  // the screen's first character, as shutting a peek they have turned past
  // moves every flow after its own, they go back to the anchor.
  // biome-ignore lint/correctness/useExhaustiveDependencies: the drawn text is the trigger, not a read: it is what sizing measures.
  useLayoutEffect(() => {
    const host = text.current
    if (!host) return
    const held = anchor.current
    const top = anchorOf(host)
    const shown = shows(host, held)
    const seen = shows(host, top)
    if (!sizeFlows(host) || !shown || shows(host, held)) return
    // The anchor alone moved: on two pages it can be a heading opening the
    // right page, which a peek on the left page takes a page on. Or the
    // drawing moved the screen's first character before sizing could. The
    // reader stays either way, and what they see is the anchor now.
    if (!seen || shows(host, top)) {
      anchor.current = anchorOf(host)
      return
    }
    cancelAnimationFrame(observationFrame.current)
    const move = readingMove.current
    const retry = move && awaitsEnd(move) ? move : undefined
    setPlace((p) => backTo(p, placedBefore.current, held, retry))
  }, [paragraphs, compared])

  // biome-ignore lint/correctness/useExhaustiveDependencies: the bars' DOM is measured after a chrome commit.
  useLayoutEffect(() => {
    const move = readingMove.current
    if (panel === 'lookup') cancelObservation()
    else if (move?.end === 'covered') observe(move)
  }, [panel, bars, cancelObservation, observe])

  // At phone size the look-up's panel goes over the text, on the side of the
  // screen away from its word. Before the sight check below, which measures
  // the panel, and after the place is shown, which moves the word. The side
  // comes from the word and never from the answer, so a panel does not jump
  // as its answer arrives; only a new word or a new window size chooses again.
  // Bars shown or hidden move the edge it sits against, and leave its side.
  const [resizes, setResizes] = useState(0)
  const seated = useRef<{
    asked: LookingUp
    resizes: number
    side?: LookupSide
  }>(undefined)
  // biome-ignore lint/correctness/useExhaustiveDependencies: the bars and the pinning bar are triggers, what the panel must stay clear of; a new place is not, as a reader scrolling on from the word does not move its panel.
  useLayoutEffect(() => {
    const seat = lookUpPanelOf(text.current)
    if (panel !== 'lookup' || !lookingUp || !seat) {
      seated.current = undefined
      return
    }
    const was = seated.current
    const same =
      was && (was.asked === lookingUp || answers(was.asked, lookingUp))
    let side: LookupSide | undefined
    if (sidebarLayout()) {
      unseatLookup(seat)
    } else {
      const word =
        lookingUp.offScreen || lookingUp.edition !== place?.edition
          ? undefined
          : rangeIn(text.current, lookingUp.block, litRange(lookingUp))
      side = seatLookup(
        seat,
        word,
        same && was.resizes === resizes ? was.side : undefined,
        was?.asked !== lookingUp,
      )
      // A window turned with the word scrolled away has no word to choose by.
      if (!side && same && was.side) {
        side = seatLookup(seat, undefined, was.side)
      }
    }
    seated.current = { asked: lookingUp, resizes, side }
  }, [panel, lookingUp, resizes, bars, pinning])

  // The word a look-up is on stays in sight, the one thing that may move the
  // place when a docked panel opens: the text set in beside the panel can
  // reflow it off the screen. Measure for each word and answer drawn, and
  // again when a re-layout puts the place back, which can leave the word off
  // the page the sight check showed. Only while the reader is where they
  // asked it: a Japanese answer replaces `lookingUp` and not the number in
  // `asking`, and the position catches a move whose scroll is yet to be sent.
  const sightChecked = useRef<{
    asking: number
    word: LookingUp
    answer: Looked
    place: Place | undefined
  }>(undefined)
  useLayoutEffect(() => {
    const host = text.current
    if (panel !== 'lookup' || !lookingUp || !host) return
    const seen = sightChecked.current
    if (
      seen?.word === lookingUp &&
      seen.answer === lookedDrawn &&
      seen.place === place
    ) {
      return
    }
    sightChecked.current = {
      asking: asking.current,
      word: lookingUp,
      answer: lookedDrawn,
      place,
    }
    if (seen?.asking !== asking.current) movedOn.current = false
    else if (
      !scrolledTo(host, placedAt.current) &&
      !scrolledTo(host, sightLeft.current)
    ) {
      movedOn.current = true
    }
    if (movedOn.current) return
    const { block, range } = lookingUp
    const word =
      !lookingUp.offScreen &&
      lookingUp.edition === place?.edition &&
      range.start < range.end
        ? rangeIn(host, block, range)
        : undefined
    if (word) {
      const over = host
        .closest('.book-reader')
        ?.querySelectorAll(
          `${LOOK_UP_PANEL}, .reader-top-bar, .reader-bottom-bar`,
        )
      const [left, top] = [host.scrollLeft, host.scrollTop]
      bringIntoSight(
        host,
        word,
        [...(over ?? [])].map((cover) => cover.getBoundingClientRect()),
      )
      const moved = host.scrollLeft !== left || host.scrollTop !== top
      if (moved) {
        sightScroll.current = { left: host.scrollLeft, top: host.scrollTop }
      }
      // Brought in, the word is nearer the panel than the panel was sized for.
      const side = seated.current?.side
      const seat = lookUpPanelOf(host)
      if (side && seat && moved) seatLookup(seat, word, side)
    }
    sightLeft.current = { left: host.scrollLeft, top: host.scrollTop }
  }, [panel, lookingUp, lookedDrawn, place])

  // A hold that closes the look-up lets the text out again, and putting the
  // place back moves the words under the selection it made, so the bar goes
  // with them, unless the new place has left the selection behind. Only with
  // the mode on: with it off, a new place in one edition leaves it alone.
  // biome-ignore lint/correctness/useExhaustiveDependencies: a new place is the trigger, not a read: it is what has just moved the words.
  useLayoutEffect(() => {
    if (!lookupOn) return
    setSelected((s) => {
      const now = s && selectionIn(text.current)
      return now && !leftScreen(text.current, now) ? now : undefined
    })
  }, [place])

  // A selection is a run of the edition it was made in, so it goes, and its bar
  // with it, however the edition read changes: the page keeps its text nodes
  // over the new words, and the browser its selection of them. A scroll drops
  // the bar alone, so the browser's goes whether or not the bar is up. It is
  // left alone where it no longer starts in the text: clearing it as the search
  // box has the focus stops WebKit typing there.
  // biome-ignore lint/correctness/useExhaustiveDependencies: the edition read is the trigger, not a read; a selection made in it changes nothing here.
  useLayoutEffect(() => {
    const selection = window.getSelection()
    if (
      selection?.rangeCount &&
      text.current?.contains(selection.getRangeAt(0).startContainer)
    ) {
      selection.removeAllRanges()
    }
    setSelected(undefined)
  }, [shownEdition])

  // A resized window lays the text out again, so it goes back to the anchor
  // the last scroll left, which a paged layout would otherwise slide off. Not
  // measured now: the text has already been laid out at the new width.
  useEffect(() => {
    const keep = () => {
      cancelObservation()
      setPlace((p) => backTo(p, placedBefore.current, whole(anchor.current)))
      setResizes((n) => n + 1)
    }
    window.addEventListener('resize', keep)
    return () => window.removeEventListener('resize', keep)
  }, [cancelObservation])

  // To edition `to`, at the counterpart of the block at the top, lit, or at
  // `landing`, a place already in `to`, which a search match is.
  const swapTo = useCallback(
    (to: string, landing?: { block: number; at: number }) => {
      if (!book || !place || to === place.edition) return
      clearConflictBanner()
      const from = topBlock(text.current)
      const read = book.editions[place.edition].blocks.length
      // Compared, a last row holding only the other columns' blocks is named
      // past the end of the edition read, which has nothing there to find a
      // counterpart of: the swap lands on, and lights, that row's own blocks.
      const past =
        comparing && from >= read
          ? topRowOf(book, text.current, columnKeys)?.[columnKeys.indexOf(to)]
          : undefined
      const row = past && past[1] > past[0] ? past : undefined
      const near = Math.min(from, read - 1)
      const block =
        landing?.block ?? row?.[0] ?? counterpart(book, place.edition, to, near)
      savePlacing({ edition: to, block, at: landing?.at })
      if (!landing) setLit(row ?? span(book, place.edition, to, near))
      setPeek(undefined)
      setPaired(undefined)
      stopReading.current?.()
      // Each edition is read at its own pace in characters: a translation
      // runs shorter or longer than its original.
      session.current.paced = { since: Date.now(), read: 0 }
    },
    [book, place, comparing, columnKeys, savePlacing, clearConflictBanner],
  )
  // A match gone to, by the list, Enter, `]` or `[`: the text placed at its
  // first character, in its own edition, and lit.
  const goToMatch = useCallback(
    (m: Match) => {
      if (!place) return
      clearConflictBanner()
      heldMatch.current = m
      setFound({ match: m, drawn: true })
      if (m.edition !== place.edition) {
        swapTo(m.edition, { block: m.block, at: m.start })
        return
      }
      savePlacing({ edition: m.edition, block: m.block, at: m.start })
    },
    [place, swapTo, savePlacing, clearConflictBanner],
  )
  // Where the reader is, for a step with no match to go on from (`steppedFrom`)
  // or one no longer listed: what the last scroll or placing left in the anchor,
  // as `readingAt` reads it. A figure after its block, as one closing the book
  // is, is past all of that block's words.
  const here = useCallback((): Here | undefined => {
    if (!book || !place) return undefined
    const { block, at } = readingAt(text.current, anchor.current)
    return {
      edition: place.edition,
      block,
      at: (anchor.current.figure ?? 0) > 0 ? Number.POSITIVE_INFINITY : at,
      order: editionOrder(book),
    }
  }, [book, place])
  // The match a step goes on from: the one last gone to, in the edition read,
  // while it is held or its first character is on the screen. Going to a match
  // holds it, and the text laid out again keeps the hold whatever page it then
  // shows (`Place.relaid`): a figure can push its words off the page, a layout
  // may give no box to measure, and a step from behind it would land on it
  // again and never move on. A hand move or a navigation ends the hold; once
  // the match is off the screen too, a step goes from the reader's place.
  const steppedFrom = useCallback((): Match | undefined => {
    const match = found?.match
    if (!match || match.edition !== place?.edition) return undefined
    const held = heldMatch.current === match
    return held || matchShows(text.current, match) ? match : undefined
  }, [found, place])

  // The character at the top in the edition read: compared and paged, the
  // page's first of that edition (`Anchor.read`), as Back keeps it, since the
  // row's first block can lie pages back. Else `topOf`'s, which compared is a
  // row's start, or at a last row of only the other columns' blocks, the start
  // of that edition's last block.
  const topRead = useCallback(() => {
    const read = keepsRead(text.current)
      ? anchorOf(text.current).read
      : undefined
    if (read) return read
    const top = topOf(text.current)
    if (!book) return top
    const last = book.editions[place?.edition ?? book.hub].blocks.length - 1
    return top.block > last ? { block: last, at: 0 } : top
  }, [book, place])
  // Aloud from sentence `from` of the edition read, at `rate`, in the
  // edition's own language, which a device with no voice for it says rather
  // than reading in another's.
  const readFrom = useCallback(
    (from: number, rate: number) => {
      if (!book || !place) return
      const reading = book.editions[place.edition]
      const lang = reading.language
      showNotice(undefined)
      if (lang && hasVoice(lang) === false) {
        showNotice(`This device has no voice for ${lang}.`)
        return
      }
      aloudAt.current = from
      let ended = false
      const stop = speak(
        sentenceTexts(reading),
        from,
        lang,
        Math.min(RATES[1], Math.max(RATES[0], rate)),
        {
          onSentence: (i) => {
            aloudAt.current = i
            setSpeaking(i)
          },
          onEnd: () => {
            ended = true
            stopReading.current = undefined
            setAloud(false)
            setSpeaking(undefined)
          },
          onFail: () =>
            showNotice(
              `This device could not read ${lang ?? 'this book'} aloud.`,
            ),
        },
      )
      // A stop kept after its reading ended would take Escape and `r` from
      // then on, doing nothing with them.
      if (!ended) {
        stopReading.current = stop
        setAloud(true)
      }
    },
    [book, place, showNotice],
  )
  // From the sentence the page or screen starts with, at the speed set.
  const readFromTop = useCallback(() => {
    if (!book || !place) return
    const { block, at } = topRead()
    readFrom(
      sentenceAt(book.editions[place.edition].blocks, block, at),
      sliceFor(prefs, readAloudModule).rate,
    )
  }, [book, place, prefs, topRead, readFrom])

  useEffect(() => {
    if (!interactive) return
    function act(intent: Intent, boundaryKey: boolean) {
      if (!book || !place) return
      // Compared, a swap reads the second column, so the columns turn as
      // they are seen rather than by the editions' order.
      if (intent.kind === 'toggle') {
        swapTo(
          comparing && columnKeys[1]
            ? columnKeys[1]
            : nextEdition(book, place.edition),
        )
      } else if (intent.kind === 'view') swapTo(intent.edition)
      else if (intent.kind === 'account') setPanel('account')
      else if (intent.kind === 'step') {
        turnReading(
          intent.by,
          boundaryKey ? { interaction: 'keyboard' } : undefined,
        )
      } else if (intent.kind === 'library') onLeave()
    }
    function onKey(event: KeyboardEvent) {
      if (!input.current.interactive || !book || event.metaKey) return
      // AltGr (Ctrl+Alt on Windows) is how some layouts type [ and ] at all.
      if (
        (event.ctrlKey || event.altKey) &&
        !event.getModifierState('AltGraph')
      ) {
        return
      }
      // A field takes every key, a button keeps the keys that press it, and
      // a panel keeps its own but Escape, which closes it. A slider's or a
      // radio's keys are its arrows, so in a panel it lets Escape through.
      const control = controlKind(event.target)
      if (
        control === 'text' &&
        !(
          event.key === 'Escape' &&
          inPanel(event.target) &&
          ESCAPING_INPUTS.has((event.target as HTMLInputElement).type)
        )
      ) {
        return
      }
      if (
        control === 'button' &&
        (event.key === ' ' || event.key === 'Enter')
      ) {
        return
      }
      const own = registry
        .all()
        .flatMap((m) => m.keys ?? [])
        .find((k) => k.key === event.key)
      if (event.key !== 'Escape' && inPanel(event.target)) {
        if (
          (panel === 'help' && own?.intent === HELP_TOGGLE) ||
          (panel === 'settings' && own?.intent === SETTINGS_TOGGLE)
        ) {
          event.preventDefault()
          setPanel(undefined)
        }
        return
      }
      // A figure open full size is over everything, the text's keys too.
      if (figure) {
        if (event.key === 'Escape') setFigure(undefined)
        return
      }
      // So is a footnote, which one Escape closes and nothing else.
      if (footnote) {
        if (event.key === 'Escape') setFootnote(undefined)
        return
      }
      if (event.key === 'Escape') {
        if (stopReading.current) stopReading.current()
        else if (pinning) setPinning(undefined)
        else if (selected) {
          window.getSelection()?.removeAllRanges()
          setSelected(undefined)
        } else if (peek) setPeek(undefined)
        else if (paired) setPaired(undefined)
        else if (panel) setPanel(undefined)
        else if (boundary.bannerState.kind !== 'hidden') disarm()
        // The bars only while the keyboard holds them (`useKeyboardBars`),
        // else the reader itself, by its way back.
        else if (keyboardBars.held()) setBars(false)
        else onLeave()
        return
      }
      if (event.key === 'Tab' && !bars) {
        event.preventDefault()
        keyboardBars.shown()
        setBars(true)
        return
      }
      if (
        !pagedPref &&
        (event.key === 'ArrowDown' || event.key === 'ArrowUp')
      ) {
        const host = text.current
        if (!host) return
        const forward = event.key === 'ArrowDown'
        const edge = scrollEdges(host, 2, scrollAxis)
        if (forward ? edge.atEnd : edge.atStart) {
          event.preventDefault()
          if (event.repeat && conflictBannerRef.current) return
          act({ kind: 'step', by: forward ? 1 : -1 }, !event.repeat)
        } else if (event.repeat && conflictBannerRef.current) {
          event.preventDefault()
        }
        return
      }
      const binding = BOOK_KEYS.find((b) => b.keys.includes(event.key))
      const intent = binding?.resolve(event.key, editionOrder(book))
      if (intent) {
        event.preventDefault()
        if (event.repeat && conflictBannerRef.current) return
        const screenKey = event.key === 'PageDown' || event.key === 'PageUp'
        act(
          vertical ? readLeftward(event.key, intent) : intent,
          !event.repeat && (pagedPref || vertical || screenKey),
        )
        return
      }
      if (own?.intent === PEEK_TOGGLE && !comparing) {
        const at = topBlock(text.current)
        setPeek((p) =>
          p?.block === at && p.sentence === undefined
            ? undefined
            : { block: at },
        )
      }
      const to = own && PANELS[own.intent]
      if (to) setPanel((p) => (p === to ? undefined : to))
      // Not typed into the box it opens, nor taken by Firefox's own find.
      if (own?.intent === SEARCH_TOGGLE) event.preventDefault()
      if (own?.intent === SEARCH_NEXT || own?.intent === SEARCH_PREVIOUS) {
        const next = stepFrom(
          matches,
          steppedFrom(),
          own.intent === SEARCH_NEXT ? 1 : -1,
          here(),
        )
        if (next) goToMatch(next)
      }
      if (place && notes.ready && own?.intent === NEW_INTENT) {
        const note = newNote(
          place.edition,
          topRead().block,
          DEFAULT_COLOUR,
          new Date(),
        )
        notes.change([...notes.notes, note])
        setOpenNote(note.id)
        setPanel('note')
      }
      if (own?.intent === READ_INTENT) {
        if (stopReading.current) stopReading.current()
        else readFromTop()
      }
      if (own?.intent === LOOKUP_TOGGLE) setPrefs(lookupToggled)
      // Only while two pages can apply, where its switch is live.
      if (own?.intent === TWO_PAGES_INTENT && spreadable) {
        askLayout(twoPagesToggled)
      }
      if (own?.intent === FULLSCREEN_TOGGLE_INTENT && fullscreen.supported) {
        event.preventDefault()
        fullscreen.toggle()
      }
      if (own?.intent === UNDO_INTENT) notes.undo()
      if (own?.intent === REDO_INTENT) notes.redo()
      if (own?.intent === PIN_INTENT && admin && pinnable) {
        setPinning((p) => (p ? undefined : {}))
      }
      if (place && own && TEXT_SIZE_INTENTS.has(own.intent)) {
        resizeText((p) => resized(p, own.intent))
      }
    }
    window.addEventListener('keydown', onKey)
    return () => window.removeEventListener('keydown', onKey)
  }, [
    interactive,
    boundary.bannerState.kind,
    disarm,
    scrollAxis,
    pagedPref,
    book,
    place,
    panel,
    peek,
    paired,
    bars,
    keyboardBars,
    onLeave,
    setPrefs,
    notes,
    admin,
    pinning,
    selected,
    pinnable,
    comparing,
    columnKeys,
    figure,
    footnote,
    matches,
    swapTo,
    goToMatch,
    here,
    steppedFrom,
    vertical,
    resizeText,
    spreadable,
    turnReading,
    topRead,
    readFromTop,
    fullscreen.supported,
    fullscreen.toggle,
    askLayout,
  ])

  // The route hears once that the text is drawn (`onDrawn`): `book` and
  // `place` are what the render past the guards below draws it from.
  const toldDrawn = useRef(false)
  const textDrawn = book !== undefined && place !== undefined
  useEffect(() => {
    if (staged || !textDrawn || toldDrawn.current) return
    toldDrawn.current = true
    onDrawn?.()
  }, [staged, textDrawn, onDrawn])

  const toldStageError = useRef(false)
  const missingEdition = textDrawn && (!edition || !layout)
  useEffect(() => {
    if (!staged || !onStageError || toldStageError.current) return
    const failure: LoadFailure | undefined = failed
      ? { kind: 'thrown', message: failed }
      : missingEdition
        ? { kind: 'thrown', message: 'This work has no book edition to read.' }
        : undefined
    if (!failure) return
    toldStageError.current = true
    onStageError(failure)
  }, [failed, missingEdition, onStageError, staged])

  if (failed) {
    if (staged) return null
    return (
      <Message onLeave={onLeave} phrase={leaveTo.phrase}>
        This book could not be opened: {failed}
      </Message>
    )
  }
  if (!book || !place) {
    return <main className="reader book-reader" aria-busy="true" />
  }
  if (!edition || !layout) {
    if (staged) return null
    return (
      <Message onLeave={onLeave} phrase={leaveTo.phrase}>
        This work has no book edition to read.
      </Message>
    )
  }

  const { entries, at } = layout
  const progress = through(at, top)
  const reading = entryAt(entries, top)
  const entry = entries[reading]
  const line = lineAt(edition.blocks, top)
  const position = `${
    pages ? pageWords(pages) : `${Math.round(progress * 100)}%`
  }${line === undefined ? '' : ` · line ${line}`}`
  const chapter =
    entry &&
    `${entry.lines.at(-1)} · ${
      pages?.chapter
        ? pageWords(pages.chapter)
        : `${Math.round(
            through(at, top, entry.block, entries[reading + 1]?.block) * 100,
          )}% of the chapter`
    }`
  const elapsed = Date.now() - session.current.started
  // A pace over less than a minute's reading says nothing of the chapter.
  const paced = Date.now() - session.current.paced.since
  const pace =
    paced >= 60_000 ? session.current.paced.read / (paced / 60_000) : 0
  const ahead =
    at[entries[reading + 1]?.block ?? edition.blocks.length] - at[top]
  const time = `${timeLine({ elapsedMs: elapsed, pagesPerMin: pace, slotsLeft: ahead })}${
    pace > 0 && entry ? ' in the chapter' : ''
  }`
  const fade = fadeStyle(motion, shown)
  const twoPagesIdle = comparing
    ? 'not while editions are compared'
    : vertical && !canSpreadVertically()
      ? 'not for vertical text in this browser'
      : undefined
  // The editions on screen, any of which can be Japanese and so take
  // furigana or vertical text.
  const shownEditions = (
    comparing
      ? columnKeys
      : interlinear
        ? [place.edition, other]
        : [place.edition]
  ).map((key) => book.editions[key])
  const toggle = (to: Panel) => setPanel((p) => (p === to ? undefined : to))
  const opening = (note: string) => {
    setOpenNote(note)
    setPanel('note')
  }
  const highlight = (colour: string, thenWrite: boolean) => {
    if (!selected) return
    const note = newNote(
      place.edition,
      selected.block,
      colour,
      new Date(),
      selected.range,
    )
    notes.change([...notes.notes, note])
    window.getSelection()?.removeAllRanges()
    setSelected(undefined)
    if (thenWrite) opening(note.id)
  }
  const pick = async (side: 'left' | 'right', block: number | null) => {
    if (!pinning || !pinnable) return
    if (side === 'left') {
      setPinning({ left: block ?? undefined })
      return
    }
    if (pinning.left === undefined) return
    const request = pinRequest(
      book,
      columnKeys[0],
      columnKeys[1],
      pinning.left,
      block,
    )
    setPinning(undefined)
    if (!request) {
      showNotice(
        'A pin joins the hub to another edition; compare one with the hub.',
      )
      return
    }
    try {
      await putPin(work, request)
      setBook(await getBook(work))
      // In the edition read as the pin's answer lands, which a swap made
      // while it was out has changed.
      const at = kept(text.current, anchor.current)
      setPlace((p) => p && { edition: p.edition, ...at, relaid: true })
      showNotice(undefined)
    } catch (why) {
      showNotice(`The pin was not kept: ${String(why)}`)
    }
  }
  const editing = notes.notes.find((note) => note.id === openNote)
  // Settings that leave the layout untouched (theme colour, page transition,
  // read-aloud rate) must not re-place or re-scroll the page.
  const change = (id: string, key: string, raw: unknown) => {
    const to: PrefsChange = (map) => fieldChanged(map, registry, id, key, raw)
    // A change made while another waits joins it: a Reset still waiting would
    // undo it.
    if (asked || laysOutAfresh(prefs, to(prefs))) askLayout(to)
    else setPrefs(to)
  }
  const go = (block: number) => {
    clearConflictBanner()
    savePlacing({ edition: place.edition, block })
  }
  const restoreBannerFocus = () => {
    const host = text.current
    if (!host) return
    if (!host.hasAttribute('tabindex')) host.tabIndex = -1
    host.focus({ preventScroll: true })
  }
  const acceptConflictOffer = () => {
    const banner = conflictBannerRef.current
    if (!banner) return
    const restoreFocus = Boolean(
      document.activeElement?.closest('.position-conflict-banner'),
    )
    clearConflictBanner()
    window.clearTimeout(tapWait.current)
    tapWait.current = undefined
    disarm()
    cancelObservation()
    save.cancel()
    readingPlace.current = undefined
    freshPlace.current = undefined
    readingPosition.current = undefined
    landAtEnd.current = false
    const { offered } = banner
    if (!Object.hasOwn(book.editions, offered.edition)) {
      const detailEdition = detailRef.current?.editions?.find(
        (e) => e.key === offered.edition,
      )
      const isComicOffer =
        offered.end?.kind === 'comic' ||
        (detailEdition !== undefined && detailEdition.book !== true)
      if (isComicOffer && navContext?.navigator) {
        navContext.navigator.push(`/read/${encodeURIComponent(work)}`)
      } else if (restoreFocus) {
        restoreBannerFocus()
      }
      return
    }
    if (restoreFocus) restoreBannerFocus()
    const targetEdition = book.editions[offered.edition]
    const targetLast = Math.max(0, targetEdition.blocks.length - 1)
    if (offered.edition !== place.edition) {
      setLit(undefined)
      setPeek(undefined)
      setPaired(undefined)
      stopReading.current?.()
      session.current.paced = { since: Date.now(), read: 0 }
    }
    if (offered.end !== undefined) {
      const accepted: StoredProgress = {
        edition: offered.edition,
        slot: Math.max(0, Math.min(offered.slot, targetLast)),
        end: offered.end,
      }
      savedPosition.current = accepted
      restoreEnd.current =
        offered.end.kind === 'epub' &&
        offered.end.revision === targetEdition.progress_revision
          ? accepted
          : undefined
      setPlace({ edition: offered.edition, block: targetLast })
      return
    }
    const targetBlock = Math.max(0, Math.min(offered.slot, targetLast))
    restoreEnd.current = undefined
    savedPosition.current = { edition: offered.edition, slot: targetBlock }
    setPlace({ edition: offered.edition, block: targetBlock })
  }
  const dismissConflictBanner = () => {
    const banner = conflictBannerRef.current
    if (!banner) return
    const restoreFocus = Boolean(
      document.activeElement?.closest('.position-conflict-banner'),
    )
    clearConflictBanner()
    if (restoreFocus) restoreBannerFocus()
    cancelObservation()
    save.cancel()
    const host = text.current
    const slot = host
      ? Math.min(resumeBlock(host), Math.max(0, lastBlock))
      : place.block
    const end =
      revision && host && bookEndView(host, place.edition) === 'shown'
        ? ({ kind: 'epub', revision } as const)
        : undefined
    const position: StoredProgress = {
      edition: place.edition,
      slot,
      ...(end && { end }),
    }
    readingPosition.current = position
    void sendCheckedBookProgressRef.current(work, position, {
      bypassBanner: true,
      isRetry: true,
    })
  }
  // Block `block` of edition `to`, gone to by its counterpart in the edition
  // read where the link was drawn in a peek or another column, and where the
  // reader was kept for Back, the bars shown and any panel closed so Back is
  // seen.
  const jump = (to: string, block: number) => {
    // Compared and paged, a row can carry one block over many pages, so the
    // page is kept by how far into the row it is and the character read on it.
    setBack({
      edition: place.edition,
      ...(keepsRead(text.current)
        ? anchorOf(text.current)
        : topOf(text.current)),
    })
    keyboardBars.shown()
    setBars(true)
    setPanel(undefined)
    go(counterpart(book, to, place.edition, block))
  }
  // A footnote's reference opens the note beside it; any other in-book link
  // goes to its block. `leaving` runs only for a link that leads somewhere.
  const follow = (link: HTMLElement, leaving?: () => void) => {
    const to = link.dataset.linkEdition
    const block = Number(link.dataset.linkBlock)
    if (!to || !book.editions[to]?.blocks[block]) return
    leaving?.()
    if (link.dataset.linkNote === undefined) {
      jump(to, block)
      return
    }
    const { left, right, top, bottom } = link.getBoundingClientRect()
    setFootnote({ edition: to, block, near: { left, right, top, bottom } })
  }
  // The cards look-up `n` asked for end its hold, unless a later look-up has
  // started, the panel has closed or the wait has run out: drawn then, they
  // would be another look-up's, or move what is drawn already.
  const settle = (
    n: number,
    m: number,
    again: boolean,
    cards: CharacterCard[],
    name?: { start?: number; length?: number },
  ) => {
    if (n !== asking.current || m !== cardsAsked.current) return
    setNamed((was) => (was?.waited && !again ? was : { cards, ...name }))
  }
  // Who `from` names. The server looks for a name from its start, and where
  // a tap sends `before`, the words before the one tapped, from each of
  // those first, so that a tap on a later word of a name can find it.
  const askCharacters = (
    block: number,
    from: string,
    before = '',
    again?: { earlier: boolean },
  ) => {
    lastAsked.current = { block, from, before }
    if (edition.characters !== true) {
      setNamed(undefined)
      return
    }
    const n = asking.current
    const m = ++cardsAsked.current
    // Asked again, what is drawn stays until the answer replaces the cards,
    // rather than the panel falling back to its hold under the switch.
    if (!again) setNamed({})
    getCharacters(work, place.edition, {
      block,
      text: charactersText(from),
      before,
      earlier:
        again?.earlier ??
        sliceFor(prefs, lookupModule).includeEarlierBooks !== false,
    }).then(
      (answer) =>
        settle(n, m, again !== undefined, answer.characters, {
          start: answer.start,
          length: answer.length,
        }),
      // A failure leaves the dictionary to show alone, logged rather than
      // left an unhandled rejection.
      (why: unknown) => {
        console.warn('The characters a look-up names were not read', why)
        settle(n, m, again !== undefined, [])
      },
    )
  }
  // A tap on a word, with the look-up mode on, looks it up there and then:
  // Japanese by the longest dictionary word from the character tapped, which
  // only the server's answer can select, and any other language by the run of
  // letters tapped, Korean's taking in the digits written onto it, since 10년
  // is not the 년 that stands alone. Whether it looked anything up, so a tap
  // off a word, on a note's mark or on an aside keeps its usual meaning. One
  // beside the text is off every word, though the page next to it lies there
  // under the text's clip, its characters laid out but not drawn.
  const lookUpTapped = (target: Element, x: number, y: number): boolean => {
    if (!text.current?.contains(target)) return false
    if (target.closest('.book-note-mark')) return false
    if (target.closest('[data-aside]:not(rt)')) return false
    const point = text.current && offsetAtPoint(text.current, x, y)
    const block = point && edition.blocks[point.block]
    if (!point || !block) return false
    if (japanese) {
      if (!beginsWord(block.text, point.at)) return false
      const lang = JAPANESE_DICTIONARY
      const seq = ++asking.current
      askCharacters(
        point.block,
        block.text.slice(point.at),
        charactersBefore(block.text, point.at),
      )
      setLookingUp({
        edition: place.edition,
        block: point.block,
        range: { start: point.at, end: point.at },
        word: headAt(block.text, point.at, 1),
        lang,
        tap: 'longest',
      })
      setLooked({ kind: 'looking' })
      setPanel('lookup')
      lookUpAt(lang, headAt(block.text, point.at))
        .then((answer) => {
          if (seq !== asking.current) return
          if (!answer) {
            setLooked({ kind: 'none', lang })
            return
          }
          if (answer.length > 0) {
            const range = { start: point.at, end: point.at + answer.length }
            setLookingUp({
              edition: place.edition,
              block: point.block,
              range,
              word: block.text.slice(range.start, range.end),
              lang,
              tap: 'longest',
            })
          }
          setLooked({ kind: 'found', entries: answer.entries })
        })
        .catch((why: unknown) => {
          if (seq === asking.current) {
            setLooked({ kind: 'failed', why: String(why) })
          }
        })
      return true
    }
    const word = wordAt(block.text, point.at, {
      digits: isKorean(edition.language),
    })
    if (!word) return false
    asking.current += 1
    askCharacters(
      point.block,
      block.text.slice(word[0]),
      charactersBefore(block.text, word[0]),
    )
    const range = { start: word[0], end: word[1] }
    setLookingUp({
      edition: place.edition,
      block: point.block,
      range,
      word: block.text.slice(range.start, range.end),
      lang: edition.language,
      tap: 'word',
    })
    setLooked({ kind: 'looking' })
    setPanel('lookup')
    return true
  }
  // A double tap's peek at what it was on: compared, the sentence set beside
  // it in its column, and otherwise the next edition's under its block.
  const peekAt = ({ block, sentence, column }: Tapped) => {
    if (comparing) {
      if (column && sentence !== undefined) {
        setPaired((p) =>
          p?.edition === column && p.sentence === sentence
            ? undefined
            : { edition: column, sentence },
        )
      }
      return
    }
    if (block !== undefined) {
      setPeek((p) =>
        p?.block === block && p.sentence === sentence
          ? undefined
          : { block, sentence },
      )
    }
  }
  const fontFamily = readingFontFamily(typeset.typeface, vertical)
  const textStyle = {
    '--book-text-size': `${typeset.textSize}px`,
    '--book-line-spacing': typeset.lineSpacing,
    // In pixels rather than ems, which each element would read against its
    // own size: a heading, set larger, would take a wider column than the
    // paragraphs and sit out of line with them.
    '--book-column-width': `${typeset.columnWidth * typeset.textSize}px`,
    '--book-lit-fade': `${animating ? LIT_FADE_MS : 0}ms`,
    ...(fontFamily ? { '--book-font-family': fontFamily } : {}),
  } as CSSProperties

  return (
    <main
      className="reader book-reader"
      data-fullscreen={fullscreen.active || undefined}
      inert={!interactive}
      style={rootStyle}
      data-page={typeset.page}
      data-vertical={vertical || undefined}
      data-panel={docked ? panel : undefined}
      onPointerDownCapture={(event) => {
        if (!interactive) return
        pressedOnReader.current = { x: event.clientX, y: event.clientY }
        const last = lastTap.current
        if (
          last?.toggledBars &&
          last.tapped &&
          !onPage(text.current, event.target, event.clientX) &&
          event.timeStamp - last.at < DOUBLE_TAP_MS &&
          Math.abs(event.clientX - last.tapped.x) <= DOUBLE_TAP_REACH &&
          Math.abs(event.clientY - last.tapped.y) <= DOUBLE_TAP_REACH
        ) {
          event.stopPropagation()
        }
      }}
      onPointerUpCapture={(event) => {
        if (!interactive) return
        const last = lastTap.current
        const down = pressedOnReader.current
        if (
          !last ||
          !down ||
          Math.abs(event.clientX - down.x) > TAP_SLOP ||
          Math.abs(event.clientY - down.y) > TAP_SLOP
        ) {
          return
        }
        const inPage = onPage(text.current, event.target, event.clientX)
        if (last.toggledBars && last.tapped && !inPage) {
          const near =
            Math.abs(event.clientX - last.tapped.x) <= DOUBLE_TAP_REACH &&
            Math.abs(event.clientY - last.tapped.y) <= DOUBLE_TAP_REACH
          if (near && event.timeStamp - last.at < DOUBLE_TAP_MS) {
            event.stopPropagation()
            lastTap.current = undefined
            takeTapClick(event, { mouseToo: true })
            setBars((b) => !b)
            window.getSelection()?.removeAllRanges()
            peekAt(last.tapped)
            return
          }
          // Interacting with a control outside the page ends any pending double-tap.
          lastTap.current = undefined
        }
        if (!last.lookedUp) {
          if (!inPage) lastTap.current = undefined
          return
        }
        // The first tap's panel may have moved the text from under the finger
        // or opened there, so on the page, the room beside the text as well as
        // the words, or anything near the first, this tap undoes the look-up
        // and peeks at what the first was on. A control away from the first is
        // the reader's next move, and left to act.
        const second =
          inPage ||
          (Math.abs(event.clientX - last.lookedUp.x) <= DOUBLE_TAP_REACH &&
            Math.abs(event.clientY - last.lookedUp.y) <= DOUBLE_TAP_REACH)
        if (second && event.timeStamp - last.at < DOUBLE_TAP_MS) {
          event.stopPropagation()
          lastTap.current = undefined
          takeTapClick(event, { mouseToo: true })
          setPanel(undefined)
          window.getSelection()?.removeAllRanges()
          peekAt(last.lookedUp)
          return
        }
        // Too slow for that, yet let through the panel while it might have
        // been: the words under the panel are not what the reader can see.
        // Only the page: a bar drawn over the panel still takes its own press.
        const over = event.currentTarget.querySelector(LOOK_UP_PANEL)
        const box = over?.getBoundingClientRect()
        if (
          box &&
          inPage &&
          event.clientX >= box.left &&
          event.clientX <= box.right &&
          event.clientY >= box.top &&
          event.clientY <= box.bottom
        ) {
          event.stopPropagation()
          takeTapClick(event, { mouseToo: true })
        }
      }}
      // The page's presses, on the text and on the room beside it inside the
      // reading area (`onPage`): on a wide window a paged column leaves room
      // either side, read by the area's thirds as a tap on no word is. A press
      // on a bar or a panel is its own.
      onPointerDown={(event) => {
        if (!interactive || !onPage(text.current, event.target, event.clientX))
          return
        setSelected(undefined)
        pressed.current = {
          x: event.clientX,
          y: event.clientY,
          at: event.timeStamp,
          covered: boundaryDisabled,
        }
      }}
      onPointerUp={(event) => {
        if (!interactive || !onPage(text.current, event.target, event.clientX))
          return
        const down = pressed.current
        pressed.current = undefined
        if (
          !down ||
          Math.abs(event.clientX - down.x) > TAP_SLOP ||
          Math.abs(event.clientY - down.y) > TAP_SLOP ||
          event.timeStamp - down.at > TAP_HOLD
        ) {
          if (notes.ready) setSelected(selectionIn(text.current))
          if (lookupOn && panel === 'lookup') {
            // The selection may be the light still, now the bar's to keep.
            light.current = undefined
            setPanel(undefined)
          }
          return
        }
        setFound((f) => (f?.drawn ? { match: f.match, drawn: false } : f))
        const target = event.target as Element
        // A page image fills its page, so a tap on it is the page's, as one
        // on no word is: its outer thirds turn the page, and its middle
        // shows or hides the bars. It opens nothing, its page already sizing
        // it as the comic reader sizes a page, and only its picture follows a
        // link it is set in (`onPageLink`). Scrolled or compared, it is
        // drawn as any figure is, and a tap on it is a figure's. A tap that
        // is the page's takes its click, a mouse's too, which would
        // otherwise follow a web link the image is set in as well.
        const pageImage =
          pagedPref && !comparing ? target.closest('[data-page-image]') : null
        const pagesOwn =
          pageImage !== null &&
          !onPageLink(text.current, pageImage, event.clientX, event.clientY)
        if (pagesOwn) {
          // A mousedown after this, as a finger's is, or before it, as a
          // mouse's is, would leave focus on that link, and Enter and Space
          // with it. So one after is held, and focus leaves whatever holds
          // it, a link a page away too, as a press on words would take it.
          takeTapClick(event, { keepFocus: true, mouseToo: true })
          ;(document.activeElement as HTMLElement | null)?.blur()
        }
        // An image set in a link is the link's, below.
        const tapped =
          pagesOwn || target.closest('[data-link]')
            ? undefined
            : (target.closest<HTMLImageElement>('img.book-inline-image') ??
              target
                .closest('[data-figure]')
                ?.querySelector<HTMLImageElement>('img'))
        if (tapped) {
          // Not the first of a double tap, which would peek on the next,
          // and an earlier tap's bar toggle or wait stopped, which would
          // leave bars open or turn the page under the image.
          if (
            lastTap.current?.toggledBars &&
            event.timeStamp - lastTap.current.at < DOUBLE_TAP_MS
          ) {
            setBars((b) => !b)
          }
          lastTap.current = undefined
          window.clearTimeout(tapWait.current)
          tapWait.current = undefined
          setFigure({
            src: tapped.getAttribute('src') ?? '',
            alt: tapped.alt,
          })
          takeTapClick(event)
          return
        }
        const picked = target
          .closest<HTMLElement>('[data-pick]')
          ?.dataset.pick?.split(':')
        if (pinning && picked) {
          void pick(picked[0] as 'left' | 'right', Number(picked[1]))
          takeTapClick(event)
          return
        }
        const link = pagesOwn
          ? null
          : target.closest<HTMLElement>('[data-link]')
        if (link) {
          // At once, and not the first of a double tap, so a second tap on
          // it neither peeks nor stops the first. A web link is the
          // browser's, which opens it in a new tab. An earlier tap's wait
          // is stopped, which would hide Back or turn the page after a jump.
          lastTap.current = undefined
          window.clearTimeout(tapWait.current)
          tapWait.current = undefined
          if (link.dataset.linkUrl === undefined) {
            follow(link)
            takeTapClick(event)
          }
          return
        }
        const noted = target.closest<HTMLElement>('[data-note]')?.dataset.note
        const hiddenLine = hideTranslation
          ? target.closest<HTMLElement>('[data-interlinear]')?.dataset
              .interlinear
          : undefined
        // A tap that neither looks a word up nor turns a page at once (both
        // below) acts after `TAP_MS`; a second tap before then stops it,
        // and one later in `DOUBLE_TAP_MS` undoes it. Either peeks, taking
        // back what the browser selected for a double or triple click.
        const page = pageTurnedBy(text.current, event.clientX)
        const area = text.current?.parentElement
        const trigger: BoundaryTrigger | undefined =
          page !== 0 && !down.covered && pagedPref && area
            ? {
                interaction: event.pointerType === 'mouse' ? 'click' : 'tap',
                anchor: pointerAnchor(area, event.clientX, event.clientY),
              }
            : undefined
        const last = lastTap.current
        const nearLast =
          !last?.tapped ||
          page === 0 ||
          (Math.abs(event.clientX - last.tapped.x) <= DOUBLE_TAP_REACH &&
            Math.abs(event.clientY - last.tapped.y) <= DOUBLE_TAP_REACH)
        const double =
          last && nearLast && event.timeStamp - last.at < DOUBLE_TAP_MS
        // A look-up acts at once, so it is the first of a double tap as a
        // link is not: the reader takes the second before it comes here.
        // With the mode on a word is looked up wherever it is (O682): an
        // outer third turns the page, below, only on a tap on no word.
        if (
          !double &&
          lookupOn &&
          lookUpTapped(target, event.clientX, event.clientY)
        ) {
          lastTap.current = {
            at: event.timeStamp,
            toggledBars: false,
            lookedUp: {
              ...tappedOn(target),
              x: event.clientX,
              y: event.clientY,
            },
          }
          window.clearTimeout(tapWait.current)
          tapWait.current = undefined
          setTapsPass(true)
          window.clearTimeout(tapsPassWait.current)
          tapsPassWait.current = window.setTimeout(
            () => setTapsPass(false),
            DOUBLE_TAP_MS,
          )
          // The tap's mousedown, held back below, is what would clear the
          // reader's selection, and an answer naming no word lights nothing
          // to replace it.
          window.getSelection()?.removeAllRanges()
          // The panel has just taken the focus, which the tap's mousedown
          // would otherwise hand to the text under the finger.
          takeTapClick(event, { keepFocus: true })
          return
        }
        if (last && double) {
          lastTap.current = undefined
          takeTapClick(event)
          if (tapWait.current !== undefined) {
            window.clearTimeout(tapWait.current)
            tapWait.current = undefined
          } else if (last.toggledBars) {
            setBars((b) => !b)
          }
          window.getSelection()?.removeAllRanges()
          peekAt(tappedOn(target))
          return
        }
        // Outer-third taps turn immediately without waiting `TAP_MS`, so a
        // quick second tap turns again unless the new page puts a link or
        // figure under the point (O596). Peeks happen on a middle-third double
        // tap, or anywhere on a word with look-up on. Compared, taps inside a
        // column still wait so double-tapping a sentence highlights its pair;
        // taps in the margin beside the columns turn immediately.
        const waitForPair =
          comparing && target.closest('[data-column]') !== null
        if (page !== 0 && !waitForPair && !panel && !noted && !hiddenLine) {
          lastTap.current = undefined
          window.clearTimeout(tapWait.current)
          tapWait.current = undefined
          // A double-click's second click there, where it turns the page
          // again, has selected a word on the page it turns from.
          window.getSelection()?.removeAllRanges()
          turnReading(page, trigger)
          // A finger's mousedown comes after the turn, onto what the new
          // page drew under it, where a web link would take focus and
          // Enter and Space with it. So it is held, and focus leaves what
          // holds it as a press on the text would.
          takeTapClick(event, { keepFocus: true })
          ;(document.activeElement as HTMLElement | null)?.blur()
          return
        }
        if (panel && !noted && !hiddenLine) {
          lastTap.current =
            page === 0
              ? {
                  at: event.timeStamp,
                  toggledBars: false,
                  tapped: {
                    ...tappedOn(target),
                    x: event.clientX,
                    y: event.clientY,
                  },
                }
              : undefined
          setPanel(undefined)
          return
        }
        // Toggling the bars acts at once so clicking the middle feels
        // immediate; a second tap within `DOUBLE_TAP_MS` still undoes
        // `toggledBars` and peeks. Note highlights, hidden interlinear lines
        // and compared-column outer-third turns keep `TAP_MS` so a double tap
        // cancels them before acting.
        const toggledBars = !panel && !noted && !hiddenLine && page === 0
        lastTap.current = {
          at: event.timeStamp,
          toggledBars,
          ...(toggledBars
            ? {
                tapped: {
                  ...tappedOn(target),
                  x: event.clientX,
                  y: event.clientY,
                },
              }
            : {}),
        }
        if (toggledBars) {
          setBars((b) => !b)
          return
        }
        tapWait.current = window.setTimeout(() => {
          tapWait.current = undefined
          if (noted) opening(noted)
          else if (hiddenLine) {
            const n = Number(hiddenLine)
            setRevealed((r) => {
              const next = new Set(r)
              if (!next.delete(n)) next.add(n)
              return next
            })
          } else if (page !== 0) turnReading(page, trigger)
        }, TAP_MS)
      }}
    >
      {bars && (
        <TopBar
          title={book.title}
          series={series ?? undefined}
          seriesLeaves={leavesToSeries}
          editionLine={
            comparing
              ? columnKeys.map((k) => book.editions[k].label).join(' · ')
              : interlinear
                ? `${edition.label} · ${book.editions[other].label}`
                : edition.label
          }
          layouts={other === undefined ? undefined : BOOK_LAYOUTS}
          layoutWords={BOOK_LAYOUT_WORDS}
          layoutMenu
          mode={askedLayout.mode}
          onMode={(to) => change(bookLayoutModule.id, 'mode', to)}
          hideTranslation={
            interlinear
              ? {
                  on: askedLayout.hideTranslation === true,
                  onToggle: () =>
                    change(
                      bookLayoutModule.id,
                      'hideTranslation',
                      askedLayout.hideTranslation !== true,
                    ),
                }
              : undefined
          }
          paged={askedLayout.paged}
          onPaged={() =>
            change(bookLayoutModule.id, 'paged', !askedLayout.paged)
          }
          twoPages={askedLayout.twoPages === true}
          onTwoPages={() =>
            change(
              bookLayoutModule.id,
              'twoPages',
              askedLayout.twoPages !== true,
            )
          }
          twoPagesIdle={twoPagesIdle}
          twoPagesKey={TWO_PAGES_KEY}
          readAloud={{
            open: panel === 'read-aloud',
            onToggle: () => toggle('read-aloud'),
          }}
          fullscreen={
            fullscreen.supported
              ? { active: fullscreen.active, onToggle: fullscreen.toggle }
              : undefined
          }
          settingsOpen={panel === 'settings'}
          onSettings={() => toggle('settings')}
          onLeave={onLeave}
          leaveWord={leaveTo.word}
          style={fade}
        />
      )}
      {bars && comparing && (
        <div className="book-columns-bar" data-ring="top" style={fade}>
          <ColumnsBar
            book={book}
            shown={columnKeys}
            textStyle={textStyle}
            margins={typeset.margins}
            paged={pagedPref}
            onChange={(next) => setOthers(next.slice(1))}
          />
        </div>
      )}
      <div
        className="book-area"
        data-laying-out={asked !== undefined || undefined}
      >
        {/* biome-ignore lint/a11y/noStaticElementInteractions: the keys are its in-book links', each a focusable `role="link"`, caught here once rather than on every link drawn. */}
        <div
          className="book-text"
          ref={text}
          data-reader-page=""
          onBlur={(event) => {
            if (event.target === event.currentTarget) {
              event.currentTarget.removeAttribute('tabindex')
            }
          }}
          style={
            comparing
              ? ({
                  ...textStyle,
                  '--columns': columnKeys.length,
                } as CSSProperties)
              : textStyle
          }
          lang={edition.language ?? undefined}
          data-edition={editionKey}
          data-typeface={typeset.typeface}
          data-page={typeset.page}
          data-margins={typeset.margins}
          data-justify={typeset.justify || undefined}
          data-indent={typeset.indent || undefined}
          data-paged={pagedPref || undefined}
          data-spread={spread || undefined}
          data-cover={(spread && opensOnCover(edition.figures)) || undefined}
          data-compared={comparing || undefined}
          data-vertical={vertical || undefined}
          data-upscale={upscale || undefined}
          onScroll={(event) => {
            const host = text.current
            // A nudge leaves `placedAt` as it was, so a slow scroll by hand
            // is the reader's once it is further than that from there. With
            // the text's length changed the scroll is `fontReflow`'s, below.
            const placing =
              placingSync.current ||
              scrolledTo(host, placedAt.current) ||
              (host !== null &&
                vertical &&
                !pagedPref &&
                nudgedFrom(host, placedAt.current, handSeen.current) &&
                (document.fonts?.status === 'loading' ||
                  scrolledTo(host, nudgeScroll.current)) &&
                progressRange.current === scrollRange(host))
            nudgeScroll.current = undefined
            // The sight check's scroll is the app moving the text, not the
            // reader: it ends no hold and saves no place.
            const sight = scrolledTo(host, sightScroll.current)
            sightScroll.current = undefined
            // Asked before a landing, whose correction is a placing.
            const turned = host !== null && turning(host)
            const sliding =
              host && verticalSlide && activeSlideTarget(host) !== undefined
            const landed =
              sliding &&
              !placing &&
              !sight &&
              event.nativeEvent.isTrusted &&
              takeSlideLanding(host)
            // Measure and save the corrected page now. Its own scroll is an
            // echo of this landing and must not start another reading move.
            if (landed && landed.corrected) {
              placedAt.current = { left: host.scrollLeft, top: host.scrollTop }
            } else if (!placing) {
              placedAt.current = undefined
            }
            const range = host ? scrollRange(host) : ''
            const reflow =
              progressRange.current !== range &&
              !(host && followsWheel(host, range, wheelScroll.current))
            const destination =
              reflow && wheelBeforeReflow(range, wheelScroll.current)
            wheelScroll.current = undefined
            progressRange.current = range
            progressLeft.current = host?.scrollLeft ?? 0
            // A font can change the vertical scroll range before loadingdone
            // restores the anchor. Keep the lookup and hold through that scroll.
            const fontReflow =
              reflow &&
              !destination &&
              !sight &&
              vertical &&
              !pagedPref &&
              document.fonts?.status === 'loading'
            if (
              !placing &&
              !sight &&
              !fontReflow &&
              (!reflow || landed || destination || sliding)
            ) {
              noteScrolling()
            }
            if (!placing && !sight && !fontReflow) {
              heldMatch.current = undefined
              movedOn.current = true
            }
            const now = topBlock(text.current)
            // Not from `top`, as last drawn: a slide's scrolls can outrun the
            // drawing, and each would count from there again.
            const read = at[now] - at[counted.current.top]
            if (read > 0 && (pagedPref ? turned : read <= MOST_READ_AT_ONCE)) {
              session.current.paced.read += read
            }
            // With the mode on the placing's own scroll leaves the selection
            // on the page, and the bar is set again beside it above.
            if (!lookupOn || !placing) setSelected(undefined)
            // Paged, the anchor is held while it is on the page, or sizing the
            // text up and down creeps back a page at a time. Scrolled, a screen
            // has no such edge: the line at the top is the reader's. A held
            // match stays the anchor through the sight check's scroll, so the
            // text laid out again, as closing a panel set in beside it does,
            // goes back to the match; with none held the anchor follows that
            // scroll, so laying out again keeps the word where it was taken.
            if (landed && landed.destination) {
              anchor.current = landed.destination
            } else if (
              !placing &&
              !fontReflow &&
              !destination &&
              !(sight && heldMatch.current) &&
              (!pagedPref || !shows(host, anchor.current))
            ) {
              anchor.current = anchorOf(host)
            }
            setTop(now)
            counted.current = { entries, top: now }
            setPages(pagesOf(text.current, entries, now))
            if (
              interactive &&
              !placing &&
              !sight &&
              !readingPlace.current &&
              destination
            ) {
              if (clearConflictAfterScroll()) return
              savePlacing({ edition: place.edition, ...destination })
            } else if (
              interactive &&
              !placing &&
              !sight &&
              (landed || (!reflow && !sliding)) &&
              !readingPlace.current
            ) {
              if (clearConflictAfterScroll()) return
              beginReadingMove()
              observeMove()
            }
          }}
          onScrollEnd={
            verticalSlide
              ? (event) => {
                  if (event.nativeEvent.isTrusted) {
                    clearSlideTarget(event.currentTarget)
                  }
                }
              : undefined
          }
          onPointerMove={(event) => {
            // A page image's link shows its pointer only where a press follows
            // it: no stylesheet can tell its picture from the room `contain`
            // leaves around it inside the image's own box.
            const figure = (event.target as Element).closest(
              '[data-page-image]',
            )
            if (!figure || !pagedPref || comparing) return
            figure
              .querySelector('a[data-link] img')
              ?.toggleAttribute(
                'data-follows',
                onPageLink(text.current, figure, event.clientX, event.clientY),
              )
          }}
          onKeyDown={(event) => {
            if (!interactive || event.key !== 'Enter') return
            const link = (event.target as Element).closest<HTMLElement>(
              '[data-link-block]',
            )
            if (!link) return
            event.preventDefault()
            follow(link)
          }}
        >
          <BookImageLoading value={bookImageLoading(pagedPref)}>
            <OpeningFigures value={openingFigures ?? NO_OPENING_FIGURES}>
              <PagedFigures value={pagedPref}>
                {compared ?? paragraphs}
              </PagedFigures>
            </OpeningFigures>
          </BookImageLoading>
        </div>
      </div>
      {bars && (
        <div
          className="reader-bottom-bar"
          data-ring="bottom"
          style={{ ...bottomBarStyle, ...fade }}
        >
          <BookProgress
            progress={progress}
            ticks={entries.map((e) => through(at, e.block))}
            label={position}
            edition={place.edition}
            onSeek={(fraction, by) => {
              const block = blockAt(at, fraction)
              // A step forward that lands in the block at the top, or compared
              // in the row at the top, would go back to its start, from a
              // later page of it: the reader stays, and the next step goes on
              // from there.
              const held = comparing
                ? topRowOf(book, text.current, columnKeys)?.[0][1]
                : undefined
              if (by !== undefined && by > 0 && block < (held ?? top + 1)) {
                return
              }
              go(block)
            }}
          />
          <div
            className="reader-readout"
            style={readoutStyle}
            // `styles/reader.css` lays the row out by these marks, as a
            // `:has()` of what the row holds would restyle the whole document
            // on every insertion (the notes, "Reader streaming, part
            // 1"). Its buttons are always here, Help with them.
            data-buttons=""
            data-help=""
          >
            <button
              type="button"
              className="reader-button"
              aria-expanded={panel === 'contents'}
              onClick={() => toggle('contents')}
            >
              Contents
            </button>
            <button
              type="button"
              className="reader-button"
              aria-expanded={panel === 'search'}
              onClick={() => toggle('search')}
            >
              Search
            </button>
            <button
              type="button"
              className="reader-button"
              aria-pressed={lookupOn}
              onClick={() => setPrefs(lookupToggled)}
            >
              Look up words
            </button>
            {back && (
              <button
                type="button"
                className="reader-button"
                onClick={() => {
                  // Out of compare and paging, which the reader may have left
                  // since, `into` would measure a box of another kind or size,
                  // so the block is placed `whole`, as a new layout places it.
                  // `read` holds in any layout but goes with `into`
                  // (`Anchor.read`), so a Back kept on a later page of a row
                  // lands on the row's first block, which can be pages before.
                  const { into: _, read: __, ...placed } = back
                  const to = keepsRead(text.current) ? back : placed
                  clearConflictBanner()
                  savePlacing(to)
                  setBack(undefined)
                }}
              >
                Back
              </button>
            )}
            <span style={readoutTextStyle}>
              {readoutRow({ position, time, chapter })}
            </span>
            {/* Where help is, as `Chrome`'s readout row ends (O425). */}
            <button
              type="button"
              className="reader-help"
              aria-label="Help"
              aria-expanded={panel === 'help'}
              title={`Help (${HELP_KEY})`}
              onClick={() => toggle('help')}
            >
              ?
            </button>
          </div>
        </div>
      )}
      {pinning && (
        <div className="book-pinning" role="status">
          <span>
            {pinning.left === undefined
              ? 'Pick a paragraph on the left to pin.'
              : 'Now pick its match on the right.'}
          </span>
          {pinning.left !== undefined &&
            pinnable &&
            pinnedBlocks(book, columnKeys[0], columnKeys[1]).has(
              pinning.left,
            ) && (
              <button
                type="button"
                className="reader-button"
                onClick={() => void pick('right', null)}
              >
                Unpin
              </button>
            )}
          <button
            type="button"
            className="reader-button"
            onClick={() => setPinning(undefined)}
          >
            Cancel
          </button>
        </div>
      )}
      {(notes.notice ?? notice?.text) && (
        <div className="book-notice-bar" role="status">
          <p className="book-notice">{notes.notice ?? notice?.text}</p>
          {!notes.notice && (
            <button
              type="button"
              className="book-notice-dismiss"
              aria-label="Dismiss notice"
              onClick={() => showNotice(undefined)}
            >
              ×
            </button>
          )}
        </div>
      )}
      {selected && (
        <SelectionBar
          near={selected.near}
          vertical={vertical}
          onHighlight={(colour) => highlight(colour, false)}
          onNote={() => highlight(DEFAULT_COLOUR, true)}
          onLookUp={() => {
            asking.current += 1
            light.current = undefined
            const block = edition.blocks[selected.block]
            const word = block.text.slice(
              selected.range.start,
              selected.range.end,
            )
            askCharacters(selected.block, word)
            setLookingUp({
              edition: place.edition,
              block: selected.block,
              range: selected.range,
              word,
              lang: japanese ? JAPANESE_DICTIONARY : edition.language,
              offScreen: leftScreen(text.current, selected),
            })
            setLooked({ kind: 'looking' })
            window.getSelection()?.removeAllRanges()
            setSelected(undefined)
            setPanel('lookup')
          }}
        />
      )}
      {panel === 'note' && editing && (
        <NoteEditor
          // Not on `updated`: drawn afresh by the write that leaving the box
          // makes, the button pressed to leave it would miss its click.
          key={editing.id}
          book={book}
          note={editing}
          onTyped={(body, at) => notes.typed(editing.id, body, at)}
          onChange={(next) =>
            notes.change(
              notes.notes.map((note) => (note.id === next.id ? next : note)),
            )
          }
          onDelete={() => {
            notes.change(notes.notes.filter((note) => note.id !== editing.id))
            setPanel(undefined)
          }}
          onClose={() => setPanel(undefined)}
        />
      )}
      {panel === 'lookup' && lookingUp && (
        <LookupPanel
          word={lookingUp.word}
          looked={lookedDrawn}
          cards={cardsDrawn}
          tapsPass={tapsPass}
          {...(edition.characters === true && {
            earlier:
              sliceFor(prefs, lookupModule).includeEarlierBooks !== false,
            // A field change, not `change`: the text is not laid out afresh.
            onEarlier: (on: boolean) => {
              setPrefs((map) =>
                fieldChanged(
                  map,
                  registry,
                  'lookup',
                  'includeEarlierBooks',
                  on,
                ),
              )
              const was = lastAsked.current
              if (was)
                askCharacters(was.block, was.from, was.before, { earlier: on })
            },
          })}
          onSave={
            notes.ready
              ? (entry) => {
                  const note = {
                    ...newNote(
                      lookingUp.edition,
                      lookingUp.block,
                      DEFAULT_COLOUR,
                      new Date(),
                      lookingUp.range,
                    ),
                    body: meaning(entry),
                  }
                  notes.change([...notes.notes, note])
                  setPanel(undefined)
                }
              : undefined
          }
          onClose={() => setPanel(undefined)}
        />
      )}
      {panel === 'notes' && (
        <NoteList
          book={book}
          notes={notes.notes}
          ready={notes.ready}
          failed={notes.failed}
          onOpen={(note) => {
            clearConflictBanner()
            // A swap, to end the peek, pairing and reading aloud of the
            // edition left.
            if (note.edition !== place.edition)
              swapTo(note.edition, { block: note.slot, at: 0 })
            else savePlacing({ edition: note.edition, block: note.slot })
            opening(note.id)
          }}
          onClose={() => setPanel(undefined)}
          onExport={() =>
            saveFile(`${book.title} words.csv`, ankiCsv(book, notes.notes))
          }
        />
      )}
      <Contents
        visible={panel === 'contents'}
        entries={entries}
        current={reading}
        onGo={go}
        onClose={() => setPanel(undefined)}
      />
      <BookSearch
        visible={panel === 'search'}
        book={book}
        edition={place.edition}
        entries={entries}
        from={steppedFrom}
        here={here}
        onPick={goToMatch}
        onResults={setMatches}
        onClose={() => setPanel(undefined)}
      />
      {panel === 'read-aloud' && (
        <ReadAloudPanel
          reading={aloud}
          rate={sliceFor(prefs, readAloudModule).rate}
          onPlay={readFromTop}
          onStop={() => stopReading.current?.()}
          onRate={(rate) => {
            change(readAloudModule.id, 'rate', rate)
            const stop = stopReading.current
            if (!stop) return
            stop()
            readFrom(aloudAt.current, rate)
          }}
          onClose={() => setPanel(undefined)}
        />
      )}
      <Help
        visible={panel === 'help'}
        // The book reader draws help whatever a stored `enabled` says, so
        // help's own keys are listed whatever it says too.
        modules={enabledModules(registry.all(), {
          ...prefs,
          [helpModule.id]: helpModule.defaults,
        }).filter((m) => fullscreen.supported || m.id !== fullscreenModule.id)}
        bindings={helpKeys(vertical)}
        putsSeriesUnder={putsSeriesUnder}
        visitor={visitor}
        onClose={() => setPanel(undefined)}
      />
      <BookSettings
        visible={panel === 'settings'}
        text={sliceFor(askedPrefs, bookTextModule)}
        layout={askedLayout}
        japanese={showsJapanese(shownEditions)}
        twoPagesIdle={twoPagesIdle}
        verticalIdle={verticalIdle(comparing, interlinear)}
        onChange={change}
        onReset={() => {
          // As `change` does, for every setting the reset puts back at once,
          // where one of them lays the text out.
          if (asked || laysOutAfresh(prefs, shownReset(prefs))) {
            askLayout(shownReset)
          } else setPrefs(shownReset)
        }}
        onClose={() => setPanel(undefined)}
        onAccount={() => setPanel('account')}
      />
      {figure && (
        <FullFigure
          {...figure}
          upscale={upscale}
          onClose={() => setFigure(undefined)}
        />
      )}
      {footnote && (
        <BookFootnote
          // A note opened from another is a dialog of its own.
          key={`${footnote.edition}:${footnote.block}`}
          block={book.editions[footnote.edition].blocks[footnote.block]}
          work={work}
          edition={footnote.edition}
          furigana={furigana}
          imageVersion={book.editions[footnote.edition].image_version}
          lang={book.editions[footnote.edition].language ?? undefined}
          page={typeset.page}
          near={footnote.near}
          onGo={() => {
            setFootnote(undefined)
            jump(footnote.edition, footnote.block)
          }}
          onFollow={(link) => follow(link, () => setFootnote(undefined))}
          onClose={() => setFootnote(undefined)}
        />
      )}
      <Account
        visible={panel === 'account'}
        onClose={() => setPanel(undefined)}
        onSignedOut={() => gate?.signOut()}
      />
      {!staged && conflictBanner && (
        <PositionConflictBanner
          key={conflictBanner.key}
          offer={conflictBanner.copy}
          chromeVisible={bars}
          onAccept={acceptConflictOffer}
          onDismiss={dismissConflictBanner}
          onDrawn={() => {
            conflictBanner.saveSession.markOfferDrawn(
              conflictBanner.offered,
              conflictBanner.answer,
              conflictBanner.refusedEdition,
              conflictBanner.cleared,
            )
          }}
        />
      )}
      {!staged && (
        <VolumeBoundaryBanner
          state={boundary.bannerState}
          anchor={boundary.anchor}
          chromeVisible={bars}
          animated={animating}
          onConfirm={boundary.confirmArmed}
        />
      )}
    </main>
  )
}

/** Whether the first and the last character of `selected` are both off the screen. */
function leftScreen(
  text: HTMLElement | null,
  { block, range }: Pick<Selected, 'block' | 'range'>,
): boolean {
  return (
    offScreen(text, { block, at: range.start }) &&
    offScreen(text, { block, at: range.end - 1 })
  )
}

/** What a tap landed on, as a double tap's peek reads it. */
interface Tapped {
  block?: number
  sentence?: number
  column?: string
}

function tappedOn(target: Element): Tapped {
  const block = target.closest<HTMLElement>('[data-block]')
  const said = target.closest<HTMLElement>('[data-sentence]')
  return {
    block: block ? Number(block.dataset.block) : undefined,
    sentence: said ? Number(said.dataset.sentence) : undefined,
    column: target.closest<HTMLElement>('[data-column]')?.dataset.column,
  }
}

/**
 * Selects `range` of block `block`'s own words in `text`, as the light on a
 * word a tap looked up, and answers the range selected.
 */
function selectRange(
  text: HTMLElement | null,
  block: number,
  range: TextRange,
): Range | undefined {
  const dom = rangeIn(text, block, range)
  const selection = window.getSelection()
  if (!dom || !selection) return undefined
  selection.removeAllRanges()
  selection.addRange(dom)
  return dom
}

/** Lets go of the selection `mine` set, unless the reader has selected something else since. */
function letGo(mine: Range | undefined) {
  const selection = window.getSelection()
  if (!mine || !selection?.rangeCount) return
  const now = selection.getRangeAt(0)
  if (
    now.compareBoundaryPoints(Range.START_TO_START, mine) === 0 &&
    now.compareBoundaryPoints(Range.END_TO_END, mine) === 0
  ) {
    selection.removeAllRanges()
  }
}

/** A book that will not open, or a work with no book: why, and the way back, named by `phrase` (`''`: not known). */
function Message({
  children,
  onLeave,
  phrase,
}: {
  children: ReactNode
  onLeave: () => void
  phrase: string
}) {
  return (
    <main className="reader book-reader" style={rootStyle}>
      <p className="book-failed">{children}</p>
      <button type="button" className="reader-button" onClick={onLeave}>
        {phrase === '' ? 'Back' : `Back to ${phrase}`}
      </button>
    </main>
  )
}

/**
 * The compared editions' names, each over its column: the one read first,
 * then each other with a choice of edition and a way to drop it, and a way to
 * add one while any is left out.
 */
function ColumnsBar({
  book,
  shown,
  textStyle,
  margins,
  paged,
  onChange,
}: {
  book: Book
  shown: string[]
  /** The text's size and column width, which the bar is laid out by to line up with the columns, outside the text as it is. */
  textStyle: CSSProperties
  margins: Margins
  paged: boolean
  onChange: (next: string[]) => void
}) {
  const left = editionOrder(book).filter((k) => !shown.includes(k))
  return (
    <div
      className="book-columns"
      role="group"
      aria-label="Columns"
      data-margins={margins}
      data-paged={paged || undefined}
      style={{ ...textStyle, '--columns': shown.length } as CSSProperties}
    >
      {shown.map((key, i) =>
        i === 0 ? (
          <span key={key} className="book-column-name">
            {book.editions[key].label}
          </span>
        ) : (
          <span key={key} className="book-column-name">
            {left.length > 0 ? (
              <span className="book-column-select-wrap">
                <select
                  className="book-column-select"
                  aria-label={`Column ${i + 1}`}
                  value={key}
                  onChange={(event) =>
                    onChange(
                      shown.map((k, j) => (j === i ? event.target.value : k)),
                    )
                  }
                >
                  {[key, ...left].map((k) => (
                    <option key={k} value={k}>
                      {book.editions[k].label}
                    </option>
                  ))}
                </select>
                <svg
                  className="book-column-select-chevron"
                  viewBox="0 0 12 12"
                  aria-hidden="true"
                >
                  <path d="M3 4.5l3 3 3-3" />
                </svg>
              </span>
            ) : (
              book.editions[key].label
            )}
            {shown.length > 2 && (
              <button
                type="button"
                className="reader-button"
                aria-label={`Remove ${book.editions[key].label}`}
                onClick={() => onChange(shown.filter((_, j) => j !== i))}
              >
                ×
              </button>
            )}
          </span>
        ),
      )}
      {left.length > 0 && (
        <button
          type="button"
          className="reader-button book-column-add"
          aria-label="Add a column"
          onClick={() => onChange([...shown, left[0]])}
        >
          +
        </button>
      )}
    </div>
  )
}

/** Where a work's compared editions are kept in this browser. */
const columnsKey = (work: string) => `taiyaku.book-columns.${work}`

/** The editions last compared besides the one read, none where unknown. */
function keptColumns(work: string): string[] {
  try {
    const kept: unknown = JSON.parse(
      localStorage.getItem(columnsKey(work)) ?? '[]',
    )
    return Array.isArray(kept) ? kept.filter((k) => typeof k === 'string') : []
  } catch {
    return []
  }
}

/**
 * Compared, the row at the top of `text`, as each column's `[start, end)` of
 * blocks. Found by its place among the rows rather than by its name: the rows
 * past the end of the edition read, holding only the others' blocks, all
 * carry that edition's length as their name.
 */
function topRowOf(
  book: Book,
  text: HTMLElement | null,
  shown: string[],
): [number, number][] | undefined {
  const child = text && topChild(text)
  const index = text && child ? itemsIn(text).indexOf(child) : -1
  return index < 0 ? undefined : columns(book, shown)[index]
}

/**
 * What a peek shows: the next edition's counterpart of a block, or of one of
 * its sentences, numbered through the edition.
 */
interface Peeked {
  block: number
  sentence?: number
}

/** A sentence picked in a comparison, on the side it was picked. */
interface Paired {
  edition: string
  sentence: number
}

/** A compared row's name, each column's first block, or none for no row. */
const rowKey = (row: [number, number][] | undefined) =>
  row?.map(([start]) => start).join('-') ?? ''

/**
 * The units of what interlinear sets under block `block`'s sentences, which
 * take room in its flow as its own words do (`flowSpans`'s `extra`).
 */
function underUnits(
  under: Parameters<typeof Interlinear>[0]['under'],
  firsts: number[],
  block: number,
): number {
  let units = 0
  for (let n = firsts[block]; n < firsts[block + 1]; n++) {
    const set = setUnder(under.map, n)
    for (const { text, marks } of set ? under.texts.slice(...set) : []) {
      const images = marks.filter((mark) => mark.kind === 'image').length
      units += textUnits(text) + FIGURE_UNITS * images
    }
  }
  return units
}

/** An edition's figures by the block each is set before, looked up once a block. */
function figuresBefore(figures: Figure[] = []): Map<number, Figure[]> {
  const by = new Map<number, Figure[]>()
  for (const figure of figures) {
    const at = by.get(figure.before)
    if (at) at.push(figure)
    else by.set(figure.before, [figure])
  }
  return by
}

/** A block with no notes on it, shared so its props stay the same from one drawing to the next. */
const NO_NOTES: Shown[] = []
/** A block with no translation tapped open, shared for the same reason. */
const NONE_REVEALED: ReadonlySet<number> = new Set()

/**
 * Block `index` of the edition read, after the figures set before it. Memoised,
 * and handed only its own share of the reader's state (the sentence lit, a
 * match, a peek, the translations tapped open), so a placing, a sentence read
 * aloud or a peek draws again only the blocks whose words change, not the
 * thousands an edition runs to.
 */
const BookBlock = memo(function BookBlock({
  index,
  block,
  first,
  figures,
  notes,
  lit,
  litSentence,
  foundStart,
  foundEnd,
  peeked,
  peekSentence,
  under,
  hideTranslation,
  revealed,
  work,
  edition,
  imageVersion,
  furigana,
  vertical,
}: {
  index: number
  block: Block
  first: number
  figures: Figure[] | undefined
  notes: Shown[]
  lit: boolean
  litSentence: number | undefined
  foundStart: number | undefined
  foundEnd: number | undefined
  peeked: Parameters<typeof Peek>[0] | undefined
  peekSentence: number | undefined
  under: Parameters<typeof Interlinear>[0]['under'] | undefined
  hideTranslation: boolean
  revealed: ReadonlySet<number>
  work: string
  edition: string
  imageVersion: string | undefined
  furigana: boolean
  vertical: boolean
}) {
  const Block = block.heading ? 'h2' : 'p'
  const highlights = notes
    .filter(({ note, own }) => own && note.text)
    .map(({ note }) => note)
  const dots = notes.filter(({ note, own }) => !own || !note.text)
  return (
    <>
      <Figures
        figures={figures}
        work={work}
        edition={edition}
        imageVersion={imageVersion}
      />
      <Block
        data-block={index}
        data-line={block.line ?? undefined}
        data-lit={lit || undefined}
        data-note-mark={dots.length > 0 || undefined}
      >
        {dots.map(({ note }) => (
          <span
            key={note.id}
            className="book-note-mark"
            data-note={note.id}
            title={note.body || 'a note'}
            style={{ background: noteColour(note.color).edge }}
          />
        ))}
        <span data-text>
          <Sentences
            block={block}
            first={first}
            highlights={highlights}
            work={work}
            edition={edition}
            imageVersion={imageVersion}
            furigana={furigana}
            lit={
              litSentence === undefined
                ? undefined
                : [litSentence, litSentence + 1]
            }
            found={
              foundStart === undefined || foundEnd === undefined
                ? undefined
                : [foundStart, foundEnd]
            }
            upright={vertical}
            asideAfter={(n) => (
              <>
                {peeked && peekSentence === n && <Peek {...peeked} />}
                {under && (
                  <Interlinear
                    n={n}
                    under={under}
                    work={work}
                    furigana={furigana}
                    hidden={hideTranslation && !revealed.has(n)}
                  />
                )}
              </>
            )}
          />
        </span>
        {peeked && peekSentence === undefined && <Peek {...peeked} />}
      </Block>
    </>
  )
})

const PagedFigures = createContext(false)

/**
 * The images a book sets between its blocks, from `edition` of `work`. A
 * figure has no `data-block`, so a peek, a note and the block at the top pass
 * over it to the blocks either side, and the reader's place, where the screen
 * starts in one, names it from the block after it (`Anchor.figure`). Tapped,
 * it opens full size (`data-figure`, in the reader's `onPointerUp`), or follows
 * the link it is set in; a page image, paged and not compared, opens nothing
 * (`onPageLink`).
 */
function Figures({
  figures,
  work,
  edition,
  imageVersion,
}: {
  figures: Figure[] | undefined
  work: string
  edition: string
  /** `edition`'s `image_version`, which its images' addresses carry. */
  imageVersion?: string
}) {
  const loading = useContext(BookImageLoading)
  const paged = useContext(PagedFigures)
  const opening = useContext(OpeningFigures)
  return figures?.map((figure, k) => {
    const page = isPageImage(figure)
    const { width, height } = figure
    const sized =
      paged &&
      !page &&
      width !== undefined &&
      height !== undefined &&
      Number.isInteger(width) &&
      Number.isInteger(height) &&
      width > 0 &&
      height > 0
    const address = bookImageUrl(work, edition, figure.image, imageVersion)
    const image = (
      <img
        src={address}
        alt={figure.alt}
        width={sized ? width : undefined}
        height={sized ? height : undefined}
        style={
          sized
            ? ({ '--figure-ratio': width / height } as CSSProperties)
            : undefined
        }
        loading={figureLoading(loading, sized, opening.has(address))}
        decoding="async"
      />
    )
    return (
      <figure
        key={k}
        className="book-figure"
        data-figure
        data-page-image={page || undefined}
      >
        {figure.link ? (
          <Linked
            link={figure.link}
            edition={edition}
            label={imageLinkLabel(figure.link, figure.alt)}
          >
            {image}
          </Linked>
        ) : (
          image
        )}
      </figure>
    )
  })
}

/**
 * A figure tapped open, no larger than the screen lets it be drawn, and larger
 * than its own size only while `upscale`, the comic reader's upscale-to-fit,
 * is on. A modal `<dialog>` outside the text, so no press on it reaches the
 * text's taps; Escape (the reader's key handler, or the browser's close
 * request) or a tap beside the picture closes it, on the room `contain`
 * leaves around it inside the image too.
 */
function FullFigure({
  src,
  alt,
  upscale,
  onClose,
}: {
  src: string
  alt: string
  upscale: boolean
  onClose: () => void
}) {
  const dialog = useRef<HTMLDialogElement>(null)
  useLayoutEffect(() => {
    if (dialog.current?.open === false) dialog.current.showModal()
  }, [])
  const backdrop = useBackdropClose(
    onClose,
    (event) =>
      event.target === event.currentTarget ||
      (event.target instanceof HTMLImageElement &&
        !onPicture(event.target, event.clientX, event.clientY)),
  )
  return (
    // biome-ignore lint/a11y/useKeyWithClickEvents: the click is a tap beside the image; a keyboard closes it with Escape, the dialog's own cancel
    <dialog
      ref={dialog}
      className="book-figure-full"
      data-upscale={upscale || undefined}
      aria-label={alt || 'An image from the book'}
      onCancel={(e) => {
        // Closed by its owner no longer drawing it, so the browser never
        // closes a dialog React still holds open.
        e.preventDefault()
        onClose()
      }}
      onPointerDown={backdrop.onPointerDown}
      onClick={backdrop.onClick}
    >
      <img src={src} alt={alt} />
    </dialog>
  )
}

/**
 * A block's words, each sentence its own span numbered through the edition
 * from `first`, so a tap can name it; those in `lit` are lit, and
 * `asideAfter` sets what follows one, a peek or its translation. `found`
 * lights a search match as a run of its own. `upright`, for vertical text,
 * sets each short number across its line. Its marks are drawn as `Runs`
 * draws them, its images from `edition` of `work`.
 */
export function Sentences({
  block,
  first,
  highlights,
  work,
  edition,
  imageVersion,
  furigana,
  lit,
  found,
  upright,
  asideAfter,
}: {
  block: Block
  first: number
  highlights: Note[]
  work: string
  edition: string
  /** `edition`'s `image_version`, which its images' addresses carry. */
  imageVersion?: string
  furigana: boolean
  lit?: [number, number]
  found?: [number, number]
  upright?: boolean
  asideAfter?: (n: number) => ReactNode
}) {
  const { text, sentences, marks } = block
  const runProps = { work, edition, furigana, imageVersion }
  const sentence = (j: number, index: number, words: ReactNode) => {
    const n = first + index
    return (
      <Fragment key={j}>
        <span
          data-sentence={n}
          data-lit={(lit && n >= lit[0] && n < lit[1]) || undefined}
        >
          {words}
        </span>
        {asideAfter?.(n)}
      </Fragment>
    )
  }

  // Only slices the general renderer would draw as one plain text run.
  if (
    !marks?.length &&
    !highlights.length &&
    !found &&
    !upright &&
    sentences.every(
      ([start, end], i) =>
        Number.isInteger(start) &&
        Number.isInteger(end) &&
        start >= (i === 0 ? 0 : sentences[i - 1][1]) &&
        start < end &&
        end <= text.length,
    )
  ) {
    const plain = (key: number, words: string) => (
      <Runs key={key} runs={words} {...runProps} />
    )
    if (sentences.length === 0) return text ? [plain(0, text)] : null
    const drawn: ReactNode[] = []
    let at = 0
    for (const [i, [start, end]] of sentences.entries()) {
      if (at < start) drawn.push(plain(drawn.length, text.slice(at, start)))
      const key = drawn.length
      drawn.push(sentence(key, i, plain(key, text.slice(start, end))))
      at = end
    }
    if (at < text.length) drawn.push(plain(drawn.length, text.slice(at)))
    return drawn
  }

  return pieces(text, sentences, highlights, marks, found, upright).map(
    (piece, j) => {
      const words = <Runs key={j} runs={piece.runs} {...runProps} />
      return piece.sentence === undefined
        ? words
        : sentence(j, piece.sentence, words)
    },
  )
}

/**
 * The next edition's sentences for sentence `n`, set after the last of the
 * sentences that share them, so a translation that joins two is shown once;
 * `hidden` until tapped, to test oneself.
 */
function Interlinear({
  n,
  under,
  work,
  furigana,
  hidden,
}: {
  n: number
  under: {
    map: [number, number][]
    texts: Excerpt[]
    edition: string
    imageVersion: string | undefined
    language: string | null
  }
  work: string
  furigana: boolean
  hidden: boolean
}) {
  const set = setUnder(under.map, n)
  if (!set) return null
  return (
    <span
      className="book-interlinear"
      data-aside
      data-interlinear={n}
      data-hidden={hidden || undefined}
      lang={under.language ?? undefined}
    >
      <Excerpts
        texts={under.texts.slice(...set)}
        work={work}
        edition={under.edition}
        imageVersion={under.imageVersion}
        furigana={furigana}
      />
    </span>
  )
}

/** Excerpts of another edition drawn with their marks, a space between each. */
function Excerpts({
  texts,
  work,
  edition,
  imageVersion,
  furigana,
}: {
  texts: Excerpt[]
  work: string
  edition: string
  imageVersion: string | undefined
  furigana: boolean
}) {
  return texts.map((t, i) => (
    <Fragment key={i}>
      {i > 0 && ' '}
      <Runs
        runs={pieces(t.text, [], [], t.marks).flatMap((p) => p.runs)}
        work={work}
        edition={edition}
        imageVersion={imageVersion}
        furigana={furigana}
      />
    </Fragment>
  ))
}

/** What the next edition has for a block, set under it. */
function Peek({
  label,
  language,
  texts,
  work,
  edition,
  imageVersion,
  furigana,
}: {
  label: string
  language: string | null
  texts: Excerpt[][]
  work: string
  edition: string
  imageVersion: string | undefined
  furigana: boolean
}) {
  return (
    <span
      className="book-peek"
      data-aside
      role="note"
      aria-label={label}
      lang={language ?? undefined}
    >
      {texts.length === 0
        ? `${label} has nothing here.`
        : texts.map((t, i) => (
            <span key={i}>
              <Excerpts
                texts={t}
                work={work}
                edition={edition}
                imageVersion={imageVersion}
                furigana={furigana}
              />
            </span>
          ))}
    </span>
  )
}
