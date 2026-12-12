import { type CSSProperties, useId } from 'react'
import {
  humanize,
  nestedCount,
  nestedSummary,
  optionWord,
  type Field,
  type SliderScale,
} from './settingsPanel'

/**
 * One field's control, drawn from `field.kind` alone: `settingsPanel.ts`'s
 * `fieldsOf` infers it from the preference's type, and a choice or a slider
 * is a kind its module declares. Nothing here branches on module or key.
 *
 * **Its own file because two panels render it and they disagree about two
 * things.** The reader's `Settings.tsx` is a centred modal over artwork and
 * is dark on purpose; a browse page's View panel (`ViewMenu.tsx`) is UI
 * chrome and follows `color-scheme`. `rowStyle` is the first disagreement:
 * the reader's panel passes its own, and View passes none and draws its rows
 * from `shell.css`. `sentenceCase` is the second. Everything else — the
 * inference §4 calls "generated rather than hoped" — is shared, which is the
 * only way that claim stays true when one of the two changes.
 */
export function FieldControl({
  field,
  value,
  onChange,
  rowStyle,
  sentenceCase = false,
}: {
  field: Field
  value: unknown
  onChange: (raw: unknown) => void
  rowStyle?: CSSProperties
  /**
   * "Edition selector" and "On-select" rather than "edition selector" and
   * "on-select": the library's View panels write their words as sentences.
   * The reader's panel passes nothing and keeps the lowercase it has; a name
   * the module declares (`Field.label`) is shown as written in either.
   */
  sentenceCase?: boolean
}) {
  const word = (key: string) => {
    const text = humanize(key)
    return sentenceCase ? text.charAt(0).toUpperCase() + text.slice(1) : text
  }
  // A declared name is shown as its module wrote it, in either panel; only a
  // name made from the key takes the panel's case.
  const label = field.label ?? word(field.key)
  const { scale, initial } = field
  if (field.kind === 'slider' && scale && initial !== undefined) {
    return (
      <SliderField
        label={label}
        scale={scale}
        initial={initial}
        value={value}
        onChange={onChange}
        rowStyle={rowStyle}
      />
    )
  }
  if (field.kind === 'boolean') {
    return (
      <label style={rowStyle}>
        <span>{label}</span>
        <input
          type="checkbox"
          checked={value === true}
          onChange={(e) => onChange(e.target.checked)}
        />
      </label>
    )
  }
  if (field.kind === 'number') {
    return (
      <label style={rowStyle}>
        <span>{label}</span>
        <input
          type="number"
          min={field.range?.[0]}
          max={field.range?.[1]}
          value={typeof value === 'number' ? value : ''}
          onChange={(e) => onChange(e.target.value)}
          style={{ width: 72 }}
        />
      </label>
    )
  }
  if (field.kind === 'select') {
    return (
      <label style={rowStyle}>
        <span>{label}</span>
        <select
          value={typeof value === 'string' ? value : ''}
          onChange={(e) => onChange(e.target.value)}
        >
          {/* Declared words take the panel's case as a spelled value does:
              lowercase in the reader's panel, a sentence in View's. */}
          {(field.options ?? []).map((option) => (
            <option key={option} value={option}>
              {word(optionWord(field, option))}
            </option>
          ))}
        </select>
      </label>
    )
  }
  if (field.kind === 'string') {
    return (
      <label style={rowStyle}>
        <span>{label}</span>
        <input
          type="text"
          value={typeof value === 'string' ? value : ''}
          onChange={(e) => onChange(e.target.value)}
        />
      </label>
    )
  }
  // `'object'` — a nested per-key record such as `direction`'s `override` or
  // `regroup`'s `breaks`, keyed by edition or by volume rather than a single
  // settable value. There is no safe primitive control to infer for it (see
  // `fieldKind`'s own doc), so this shows how many entries are set and
  // leaves clearing them to the section's own Reset button, which already
  // clears the whole slice back to `defaults` — a per-edition editor would
  // need to know what "edition" means, which a generated, module-agnostic
  // panel deliberately does not.
  return (
    <div style={rowStyle}>
      <span>{label}</span>
      <span style={{ opacity: 0.7 }}>{nestedSummary(nestedCount(value))}</span>
    </div>
  )
}

/**
 * A number on its module's scale. The input runs over positions, so the
 * default sits at the track's middle, where `shell.css` marks it; what it
 * says and reports is the value, and a double-click reports the default.
 * `rowStyle` is the name's row's: on the outer `div` it would set the name,
 * the value and the track side by side.
 */
function SliderField({
  label,
  scale,
  initial,
  value,
  onChange,
  rowStyle,
}: {
  label: string
  scale: SliderScale
  initial: number
  value: unknown
  onChange: (raw: unknown) => void
  rowStyle?: CSSProperties
}) {
  const id = useId()
  const shown =
    typeof value === 'number' && Number.isFinite(value)
      ? scale.valueAt(scale.positionOf(value))
      : initial
  return (
    <div className="field-slider">
      <div className="field-slider-head" style={rowStyle}>
        <label htmlFor={id}>{label}</label>
        <output htmlFor={id}>{`${shown} ${scale.unit}`}</output>
      </div>
      <div className="field-slider-track">
        <input
          id={id}
          type="range"
          min={0}
          max={scale.last}
          step={1}
          value={scale.positionOf(shown)}
          aria-valuetext={`${shown} ${scale.spokenUnit}`}
          onChange={(e) => onChange(scale.valueAt(Number(e.target.value)))}
          onDoubleClick={() => onChange(initial)}
        />
      </div>
    </div>
  )
}
