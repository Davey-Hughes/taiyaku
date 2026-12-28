/**
 * The Align tab's list: the pairs of volumes in the state the pills name, one
 * row open at a time. `Proposals` reads the list with the inbox's counts, so
 * the tab's number and its rows move together, and hands it down.
 *
 * A decided row leaves with the next answer and takes the focus with it, so
 * the list hands the focus on to the row after it, or to the empty state once
 * none is left. A refused write asks for the list again too, as another
 * administrator may have decided the pair: its words are kept here once the
 * row that would have drawn them has gone.
 */
import { useLayoutEffect, useRef, useState } from 'react'
import { AlignSuggestionRow } from './AlignSuggestionRow'
import {
  type AlignSuggestion,
  refusedBeside,
  undoneTitle,
} from './alignSuggestions'
import type { ProposalState } from './curation'
import { EmptyState } from './EmptyState'

export function AlignSuggestions({
  suggestions,
  state,
  libraryRevision,
  onChanged,
}: {
  suggestions: AlignSuggestion[]
  /** The state `suggestions` was asked for. */
  state: ProposalState
  libraryRevision: number
  /** A write moved both the list and its counts: ask the server again. */
  onChanged: () => void
}) {
  const [expanded, setExpanded] = useState<number | null>(null)
  const [refusal, setRefusal] = useState<{
    id: number
    state: ProposalState
    title: string
    why: string
  }>()
  const box = useRef<HTMLDivElement>(null)
  /** The row whose write asked for the next answer. */
  const answered = useRef<number>(undefined)
  const drawn = useRef(suggestions)

  useLayoutEffect(() => {
    const before = drawn.current
    drawn.current = suggestions
    const id = answered.current
    if (before === suggestions || id === undefined) return
    answered.current = undefined
    const at = before.findIndex((s) => s.id === id)
    if (at < 0 || suggestions.some((s) => s.id === id)) return
    // Focus the person has moved since is theirs.
    const focused = document.activeElement
    if (focused !== null && focused !== document.body) return
    const left = new Map(suggestions.map((s, index) => [s.id, index]))
    const next =
      before.slice(at + 1).find((s) => left.has(s.id)) ?? suggestions.at(-1)
    if (next === undefined) {
      box.current?.focus()
      return
    }
    box.current
      ?.querySelectorAll<HTMLElement>('.align-line')
      [left.get(next.id) ?? 0]?.focus()
  }, [suggestions])

  if (expanded !== null && !suggestions.some((s) => s.id === expanded)) {
    setExpanded(null)
  }

  const gone =
    refusal !== undefined &&
    refusal.state === state &&
    !suggestions.some((s) => s.id === refusal.id)
  const empty = suggestions.length === 0
  return (
    <div ref={box} tabIndex={empty ? -1 : undefined}>
      {gone && (
        <p className="write-failure" role="alert">
          {refusal.title}: {refusal.why}
        </p>
      )}
      {!empty ? (
        <ul className="proposal-list">
          {suggestions.map((suggestion) => (
            <AlignSuggestionRow
              key={suggestion.id}
              suggestion={suggestion}
              state={state}
              sameDirectory={refusedBeside(suggestions, suggestion)}
              expanded={expanded === suggestion.id}
              libraryRevision={libraryRevision}
              onToggle={() =>
                setExpanded((e) => (e === suggestion.id ? null : suggestion.id))
              }
              onChanged={() => {
                answered.current = suggestion.id
                setRefusal(undefined)
                onChanged()
              }}
              onRefused={(why) => {
                answered.current = suggestion.id
                setRefusal({
                  id: suggestion.id,
                  state,
                  title: undoneTitle(suggestion),
                  why,
                })
                onChanged()
              }}
            />
          ))}
        </ul>
      ) : state === 'open' ? (
        <EmptyState kind="align-clear" />
      ) : (
        <EmptyState kind="align-decided-none" decided={state} />
      )}
    </div>
  )
}
