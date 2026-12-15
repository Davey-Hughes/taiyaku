import {
  type KeyboardEvent,
  type ReactNode,
  useEffect,
  useId,
  useRef,
  useState,
} from 'react'
import {
  type BookTypeface,
  drawnPageTransition,
  drawnText,
  LINE_SPACING,
  LINE_SPACING_STEP,
  MARGIN_WORDS,
  MARGINS,
  PAGE_TRANSITION_WORDS,
  PAGE_WORDS,
  PAGES,
  TYPEFACE_CSS,
  TYPEFACE_GROUPS,
  TYPEFACE_WORDS,
  WRITING_WORDS,
} from './bookSettings'
import { usePanelFocus } from './focus'
import {
  type BookLayoutPrefs,
  bookLayoutModule,
  PAGE_TRANSITIONS,
} from './modules/bookLayout'
import {
  type BookTextPrefs,
  bookTextModule,
  LARGEST,
  SMALLEST,
  WRITING_DIRECTIONS,
} from './modules/bookText'
import { useScrimDismiss } from './useScrimDismiss'

const TEXT = bookTextModule.id
const LAYOUT = bookLayoutModule.id

const READINGS = ['scroll', 'pages'] as const
const READING_WORDS: Record<(typeof READINGS)[number], string> = {
  scroll: 'Scroll',
  pages: 'Pages',
}

export interface BookSettingsProps {
  visible: boolean
  text: BookTextPrefs
  layout: BookLayoutPrefs
  /** Whether a shown edition is Japanese (`showsJapanese`), so Furigana and the writing direction can apply. */
  japanese: boolean
  /** Why Two pages side by side cannot apply now, as the top bar says it. */
  twoPagesIdle?: string
  /** Why the writing direction cannot apply now (`verticalIdle`). */
  verticalIdle?: string
  onChange: (id: string, key: string, raw: unknown) => void
  /** Every setting the panel shows back to its default (`shownReset`). */
  onReset: () => void
  onClose: () => void
  /** A touch reader's way into the account panel from a book (O229). */
  onAccount: () => void
}

/**
 * The book reader's settings, laid out in one scrollable list and docked to
 * the side without dimming whenever the window has room, matching iOS's
 * Appearance panel so visual changes read live beside the controls.
 */
export function BookSettings({
  visible,
  text: stored,
  layout,
  japanese,
  twoPagesIdle,
  verticalIdle,
  onChange,
  onReset,
  onClose,
  onAccount,
}: BookSettingsProps) {
  const scrim = useScrimDismiss(onClose)
  // Scrolled, the book is one flow with no pages to break or pair.
  const scrolledIdle = layout.paged ? undefined : 'only when reading in pages'
  const titleId = useId()
  const fontId = useId()
  const panelRef = useRef<HTMLDivElement>(null)
  usePanelFocus(panelRef, visible)
  if (!visible) return null
  const text = drawnText(stored)
  const set = (id: string, key: string) => (raw: unknown) =>
    onChange(id, key, raw)
  return (
    <div
      className="reader-dialog book-settings-dialog"
      role="dialog"
      aria-labelledby={titleId}
      aria-modal="true"
      {...scrim}
    >
      <div
        className="reader-dialog-panel book-settings"
        ref={panelRef}
        tabIndex={-1}
      >
        <div className="reader-panel-head">
          <h2 className="reader-panel-title" id={titleId}>
            Settings
          </h2>
          <button type="button" className="reader-button" onClick={onAccount}>
            Account…
          </button>
          <button type="button" className="reader-button" onClick={onClose}>
            Close
          </button>
        </div>
        <div className="book-settings-row book-settings-sliders">
          <Slider
            label="Size"
            min={SMALLEST}
            max={LARGEST}
            step={1}
            value={text.textSize}
            shown={`${text.textSize} px`}
            spoken={`${text.textSize} pixels`}
            ends={['A', 'A']}
            onChange={set(TEXT, 'textSize')}
          />
          <Slider
            label="Line spacing"
            min={LINE_SPACING[0]}
            max={LINE_SPACING[1]}
            step={LINE_SPACING_STEP}
            value={text.lineSpacing}
            shown={`${text.lineSpacing.toFixed(1)}×`}
            spoken={`${text.lineSpacing.toFixed(1)} times the text size`}
            onChange={set(TEXT, 'lineSpacing')}
          />
        </div>
        <Choices
          legend="Theme"
          kind="swatches"
          options={PAGES}
          value={text.page}
          onChange={set(TEXT, 'page')}
          word={(page) => (
            <>
              <span
                className="book-settings-swatch"
                data-page={page}
                aria-hidden="true"
              >
                Aa
              </span>
              <span>{PAGE_WORDS[page]}</span>
            </>
          )}
        />
        <div className="book-settings-row book-settings-inline">
          <span className="book-settings-name" id={fontId}>
            Font
          </span>
          <FontPicker
            labelId={fontId}
            value={text.typeface}
            onChange={set(TEXT, 'typeface')}
          />
        </div>
        <Choices
          legend="Reading"
          options={READINGS}
          value={layout.paged ? 'pages' : 'scroll'}
          onChange={(reading) => onChange(LAYOUT, 'paged', reading === 'pages')}
          word={(reading) => <span>{READING_WORDS[reading]}</span>}
        />
        <Choices
          legend="Page transition"
          options={PAGE_TRANSITIONS}
          value={drawnPageTransition(layout.pageTransition)}
          idle={scrolledIdle}
          onChange={set(LAYOUT, 'pageTransition')}
          word={(transition) => (
            <span>{PAGE_TRANSITION_WORDS[transition]}</span>
          )}
        />
        <Choices
          legend="Margins"
          options={MARGINS}
          value={text.margins}
          onChange={set(TEXT, 'margins')}
          word={(margins) => <span>{MARGIN_WORDS[margins]}</span>}
        />
        {japanese && (
          <Choices
            legend="Writing direction"
            options={WRITING_DIRECTIONS}
            value={text.writingDirection}
            idle={verticalIdle}
            onChange={set(TEXT, 'writingDirection')}
            word={(direction) => <span>{WRITING_WORDS[direction]}</span>}
          />
        )}
        <div className="book-settings-switches">
          <Switch
            label="Justify text"
            checked={text.justify}
            onChange={set(TEXT, 'justify')}
          />
          <Switch
            label="Indent paragraphs"
            checked={text.indent}
            onChange={set(TEXT, 'indent')}
          />
          <Switch
            label="Chapters start on a new page"
            checked={layout.chapterBreaks}
            idle={scrolledIdle}
            onChange={set(LAYOUT, 'chapterBreaks')}
          />
          <Switch
            label="Two pages side by side"
            checked={layout.twoPages}
            idle={scrolledIdle ?? twoPagesIdle}
            onChange={set(LAYOUT, 'twoPages')}
          />
          {japanese && (
            <Switch
              label="Furigana"
              checked={text.furigana}
              onChange={set(TEXT, 'furigana')}
            />
          )}
        </div>
        <button
          type="button"
          className="reader-button reader-button-wide"
          onClick={onReset}
        >
          Reset to defaults
        </button>
      </div>
    </div>
  )
}

const ORDERED_TYPEFACES: readonly BookTypeface[] = TYPEFACE_GROUPS.flatMap(
  (group) => group.options,
)

/**
 * Custom font picker so ArrowUp/ArrowDown/Home/End step through typefaces and
 * update the page live — native `<select>` popups on macOS buffer arrow keys
 * until Enter is pressed.
 */
function FontPicker({
  labelId,
  value,
  onChange,
}: {
  labelId: string
  value: BookTypeface
  onChange: (typeface: BookTypeface) => void
}) {
  const [open, setOpen] = useState(false)
  const listId = useId()
  const valueId = useId()
  const wrapRef = useRef<HTMLDivElement>(null)
  const triggerRef = useRef<HTMLButtonElement>(null)
  const listRef = useRef<HTMLDivElement>(null)
  const optionRefs = useRef(new Map<BookTypeface, HTMLButtonElement>())

  useEffect(() => {
    if (!open) return
    const current = optionRefs.current.get(value)
    current?.focus()
    current?.scrollIntoView?.({ block: 'nearest' })
    const onAway = (event: Event) => {
      const target = event.target
      if (!(target instanceof Node && wrapRef.current?.contains(target))) {
        setOpen(false)
      }
    }
    document.addEventListener('pointerdown', onAway)
    document.addEventListener('focusin', onAway)
    return () => {
      document.removeEventListener('pointerdown', onAway)
      document.removeEventListener('focusin', onAway)
    }
  }, [open, value])

  const stepTo = (key: string): BookTypeface | undefined => {
    const at = Math.max(0, ORDERED_TYPEFACES.indexOf(value))
    if (key === 'ArrowDown') {
      return ORDERED_TYPEFACES[Math.min(ORDERED_TYPEFACES.length - 1, at + 1)]
    }
    if (key === 'ArrowUp') {
      return ORDERED_TYPEFACES[Math.max(0, at - 1)]
    }
    if (key === 'Home') return ORDERED_TYPEFACES[0]
    if (key === 'End') return ORDERED_TYPEFACES.at(-1)
    return undefined
  }

  const closeToTrigger = () => {
    setOpen(false)
    triggerRef.current?.focus()
  }

  const onTriggerKeyDown = (event: KeyboardEvent<HTMLButtonElement>) => {
    const next = stepTo(event.key)
    if (next !== undefined) {
      event.preventDefault()
      event.stopPropagation()
      event.nativeEvent.stopPropagation()
      if (next !== value) onChange(next)
      return
    }
    if (event.key === 'Escape' && open) {
      event.preventDefault()
      event.stopPropagation()
      event.nativeEvent.stopPropagation()
      closeToTrigger()
    }
  }

  const onListKeyDown = (event: KeyboardEvent<HTMLDivElement>) => {
    if (event.key === 'Tab') return
    event.stopPropagation()
    event.nativeEvent.stopPropagation()
    const next = stepTo(event.key)
    if (next !== undefined) {
      event.preventDefault()
      if (next !== value) onChange(next)
      const el = optionRefs.current.get(next)
      el?.focus()
      el?.scrollIntoView?.({ block: 'nearest' })
      return
    }
    if (event.key === 'Escape' || event.key === 'Enter' || event.key === ' ') {
      event.preventDefault()
      closeToTrigger()
    }
  }

  const activeFontCss = TYPEFACE_CSS[value]
  return (
    <div className="book-settings-select-wrap" ref={wrapRef}>
      <button
        type="button"
        ref={triggerRef}
        className="book-settings-select"
        aria-labelledby={`${labelId} ${valueId}`}
        aria-haspopup="listbox"
        aria-expanded={open}
        aria-controls={open ? listId : undefined}
        style={activeFontCss ? { fontFamily: activeFontCss } : undefined}
        onClick={() => setOpen((was) => !was)}
        onKeyDown={onTriggerKeyDown}
      >
        <span id={valueId} className="book-settings-select-label">
          {TYPEFACE_WORDS[value]}
        </span>
      </button>
      <svg
        className="book-settings-select-chevron"
        viewBox="0 0 12 12"
        aria-hidden="true"
      >
        <path d="M3 4.5l3 3 3-3" />
      </svg>
      {open && (
        <div
          id={listId}
          ref={listRef}
          role="listbox"
          aria-labelledby={labelId}
          className="book-settings-font-list"
          onKeyDown={onListKeyDown}
        >
          {TYPEFACE_GROUPS.map((group) => {
            const groupLabelId = `${listId}-${group.label}`
            return (
              <div
                key={group.label}
                role="group"
                aria-labelledby={groupLabelId}
                className="book-settings-font-group"
              >
                <div
                  id={groupLabelId}
                  className="book-settings-font-group-label"
                >
                  {group.label}
                </div>
                {group.options.map((typeface) => {
                  const css = TYPEFACE_CSS[typeface]
                  return (
                    <button
                      key={typeface}
                      type="button"
                      role="option"
                      aria-selected={typeface === value}
                      tabIndex={-1}
                      data-value={typeface}
                      ref={(node) => {
                        if (node) optionRefs.current.set(typeface, node)
                        else optionRefs.current.delete(typeface)
                      }}
                      className="book-settings-font-option"
                      style={css ? { fontFamily: css } : undefined}
                      onClick={() => {
                        onChange(typeface)
                        closeToTrigger()
                      }}
                    >
                      {TYPEFACE_WORDS[typeface]}
                    </button>
                  )
                })}
              </div>
            )
          })}
        </div>
      )}
    </div>
  )
}

function Slider({
  label,
  min,
  max,
  step,
  value,
  shown,
  spoken,
  ends,
  onChange,
}: {
  label: string
  min: number
  max: number
  step: number
  value: number
  shown: string
  spoken: string
  /** Marks at the track's two ends, drawn small and large as Apple Books does. */
  ends?: [string, string]
  onChange: (value: number) => void
}) {
  const id = useId()
  return (
    <div className="book-settings-slider-group">
      <div className="book-settings-slider-head">
        <label className="book-settings-name" htmlFor={id}>
          {label}
        </label>
        <output htmlFor={id} aria-hidden="true">
          {shown}
        </output>
      </div>
      <div className="book-settings-slider">
        {ends && <span aria-hidden="true">{ends[0]}</span>}
        <input
          id={id}
          type="range"
          min={min}
          max={max}
          step={step}
          value={value}
          aria-valuetext={spoken}
          onChange={(e) => onChange(Number(e.target.value))}
        />
        {ends && (
          <span aria-hidden="true" className="book-settings-large">
            {ends[1]}
          </span>
        )}
      </div>
    </div>
  )
}

/** One choice of a few, as native radios: one tab stop, arrows between them. */
function Choices<T extends string>({
  legend,
  kind = 'segments',
  options,
  value,
  idle,
  word,
  onChange,
}: {
  legend: string
  kind?: 'segments' | 'swatches'
  options: readonly T[]
  value: string
  /** Why the choice cannot apply now; it is then disabled, with this beneath. */
  idle?: string
  word: (option: T) => ReactNode
  onChange: (option: T) => void
}) {
  const name = useId()
  const noteId = useId()
  const held = Boolean(idle)
  return (
    <fieldset
      className={
        kind === 'swatches'
          ? 'book-settings-row book-settings-choices'
          : 'book-settings-row book-settings-choices book-settings-choices-inline'
      }
      disabled={held}
      aria-describedby={held ? noteId : undefined}
    >
      <legend className="book-settings-name">{legend}</legend>
      <div
        className={
          kind === 'swatches'
            ? 'book-settings-swatches'
            : 'book-settings-segments'
        }
      >
        {options.map((option) => (
          <label key={option}>
            <input
              type="radio"
              name={name}
              value={option}
              checked={value === option}
              onChange={() => onChange(option)}
            />
            {word(option)}
          </label>
        ))}
      </div>
      {held && (
        <p id={noteId} className="reader-meta reader-note">
          {idle}
        </p>
      )}
    </fieldset>
  )
}

export function Switch({
  label,
  checked,
  idle,
  onChange,
}: {
  label: string
  checked: boolean
  /** Why the switch cannot apply now; it is then disabled, with this beneath. */
  idle?: string
  onChange: (on: boolean) => void
}) {
  const id = useId()
  const held = Boolean(idle)
  return (
    <div className="book-settings-switch">
      <label>
        <span className="book-settings-name">{label}</span>
        <input
          type="checkbox"
          role="switch"
          aria-checked={checked}
          checked={checked}
          disabled={held}
          aria-describedby={held ? id : undefined}
          onChange={(e) => onChange(e.target.checked)}
        />
      </label>
      {held && (
        <p id={id} className="reader-meta reader-note">
          {idle}
        </p>
      )}
    </div>
  )
}
