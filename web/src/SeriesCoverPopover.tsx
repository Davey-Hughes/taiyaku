/**
 * Admin-only series cover button and disclosure popover (`Series.tsx` header).
 */
import { type ChangeEvent, useEffect, useRef } from 'react'
import { Cover } from './Cover'
import { CUSTOM_COVER_ACCEPT } from './customCovers'
import type { SeriesCard } from './library'
import { usePopover } from './popover'
import type { Entry } from './reads'
import { type SeriesCoverState, useSeriesCoverState } from './seriesCover'

function SeriesCoverPopoverView({
  series,
  state,
}: {
  series: SeriesCard
  state: SeriesCoverState
}) {
  const { open, toggle, wrap, button, panelId } = usePopover()
  const fileInput = useRef<HTMLInputElement>(null)
  const wasOpen = useRef(false)
  const clearFailure = useRef(state.clearFailure)
  clearFailure.current = state.clearFailure

  // Clear alerts only when an open popover closes, not on remount after Select.
  useEffect(() => {
    if (wasOpen.current && !open) clearFailure.current()
    wasOpen.current = open
  }, [open])

  const onFileChange = (event: ChangeEvent<HTMLInputElement>) => {
    const file = event.target.files?.[0]
    event.target.value = ''
    if (file === undefined) return
    state.upload(file)
  }

  return (
    <div className="series-cover-menu" ref={wrap}>
      <button
        ref={button}
        type="button"
        className="series-cover-button"
        aria-expanded={open}
        aria-controls={panelId}
        onClick={toggle}
      >
        Cover
        <svg viewBox="0 0 12 12" aria-hidden="true">
          <path d="M3 4.5l3 3 3-3" />
        </svg>
      </button>
      <div id={panelId} className="series-cover-panel" hidden={!open}>
        <div className="series-cover-preview">
          <Cover
            src={state.previewCover}
            title={series.title}
            author={series.author}
            eager={open}
          />
        </div>
        <div className="series-cover-actions">
          <button
            type="button"
            disabled={state.busy !== undefined}
            onClick={() => {
              fileInput.current?.click()
            }}
          >
            {state.busy === 'upload'
              ? 'Uploading…'
              : state.hasCustomCover
                ? 'Replace cover'
                : 'Upload cover'}
          </button>
          {state.hasCustomCover && (
            <button
              type="button"
              disabled={state.busy !== undefined}
              onClick={() => {
                state.reset()
              }}
            >
              {state.busy === 'reset' ? 'Resetting…' : 'Reset to volume cover'}
            </button>
          )}
        </div>
        <input
          ref={fileInput}
          type="file"
          accept={CUSTOM_COVER_ACCEPT}
          hidden
          onChange={onFileChange}
        />
        {state.failure !== undefined && (
          <p className="series-cover-failure" role="alert">
            {state.failure}
          </p>
        )}
      </div>
    </div>
  )
}

function StandaloneSeriesCoverPopover({
  series,
  libraryFiltered,
  scopedEntry,
}: {
  series: SeriesCard
  libraryFiltered: boolean
  scopedEntry?: Entry<unknown>
}) {
  const state = useSeriesCoverState({
    scopeKey: String(series.id),
    series,
    libraryFiltered,
    scopedEntry,
  })
  return <SeriesCoverPopoverView series={series} state={state} />
}

type SeriesCoverPopoverProps =
  | {
      series: SeriesCard
      state: SeriesCoverState
    }
  | {
      series: SeriesCard
      libraryFiltered: boolean
      scopedEntry?: Entry<unknown>
      state?: undefined
    }

export function SeriesCoverPopover(props: SeriesCoverPopoverProps) {
  if (props.state !== undefined) {
    return <SeriesCoverPopoverView series={props.series} state={props.state} />
  }
  return (
    <StandaloneSeriesCoverPopover
      series={props.series}
      libraryFiltered={props.libraryFiltered}
      scopedEntry={props.scopedEntry}
    />
  )
}
