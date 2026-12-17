/**
 * Series cover mutation state held by `Series.tsx` so entering cover selection
 * or switching grid/table layouts keeps in-flight locks, scoped resets, and
 * failures intact.
 */
import { useEffect, useRef, useState } from 'react'
import {
  type CustomCoverResult,
  deleteSeriesCover,
  uploadSeriesCover,
} from './customCovers'
import type { SeriesCard } from './library'
import { messageOf } from './message'
import { invalidateLibraryViews } from './pageReads'
import type { Entry } from './reads'

type LocalSeriesCover =
  | { kind: 'scoped-reset'; before: Entry<unknown> | undefined }
  | ({ kind: 'cover'; fromSeries: SeriesCard } & CustomCoverResult)

export interface SeriesCoverState {
  busy: 'upload' | 'reset' | undefined
  failure: string | undefined
  clearFailure: () => void
  previewCover: string | null
  hasCustomCover: boolean
  upload: (file: File) => void
  reset: () => void
}

export function useSeriesCoverState({
  scopeKey,
  series,
  libraryFiltered,
  scopedEntry,
}: {
  scopeKey: string | undefined
  series: SeriesCard | undefined
  libraryFiltered: boolean
  scopedEntry?: Entry<unknown>
}): SeriesCoverState {
  const [busyBySeries, setBusyBySeries] = useState(
    () => new Map<number, 'upload' | 'reset'>(),
  )
  const [failureEntry, setFailureEntry] = useState<{
    scopeKey: string | undefined
    message: string
  }>()
  const [localEntry, setLocalEntry] = useState<{
    scopeKey: string | undefined
    value: LocalSeriesCover
  }>()
  const inFlight = useRef(new Set<number>())
  // A refresh or navigation can land while the mutation request is out.
  const latest = useRef({ scopeKey, series, libraryFiltered, scopedEntry })
  latest.current = { scopeKey, series, libraryFiltered, scopedEntry }

  useEffect(() => {
    setFailureEntry((prev) => (prev?.scopeKey === scopeKey ? prev : undefined))
  }, [scopeKey])

  const local =
    localEntry !== undefined && localEntry.scopeKey === scopeKey
      ? localEntry.value
      : undefined
  const scopedReset = local?.kind === 'scoped-reset'
  // A successful read can keep the same SeriesCard. Its entry still changes
  // after invalidation, while a failed read keeps the old answer alongside an error.
  const refreshed =
    scopedReset &&
    scopedEntry !== local.before &&
    scopedEntry?.stale === false &&
    scopedEntry.failure === undefined &&
    scopedEntry.answer !== undefined
  if (refreshed) setLocalEntry(undefined)
  const waiting = scopedReset && !refreshed
  const cover =
    series !== undefined &&
    local?.kind === 'cover' &&
    local.fromSeries === series
      ? local
      : undefined
  const previewCover = waiting
    ? null
    : cover
      ? cover.cover
      : (series?.cover ?? null)
  const hasCustomCover =
    !waiting && (cover?.custom_cover ?? series?.custom_cover ?? false)
  const busy = series !== undefined ? busyBySeries.get(series.id) : undefined
  const failure =
    failureEntry !== undefined && failureEntry.scopeKey === scopeKey
      ? failureEntry.message
      : undefined

  const runCoverAction = async (
    targetSeriesId: number,
    targetScopeKey: string | undefined,
    targetFiltered: boolean,
    kind: 'upload' | 'reset',
    action: () => Promise<CustomCoverResult>,
  ) => {
    if (inFlight.current.has(targetSeriesId)) return
    inFlight.current.add(targetSeriesId)
    setBusyBySeries((prev) => new Map(prev).set(targetSeriesId, kind))
    setFailureEntry((prev) =>
      prev?.scopeKey === targetScopeKey ? undefined : prev,
    )
    try {
      const result = await action()
      if (latest.current.scopeKey === targetScopeKey) {
        // DELETE chooses from every library; the scoped read supplies this fallback.
        const currentSeries = latest.current.series
        if (kind === 'reset' && targetFiltered) {
          setLocalEntry({
            scopeKey: targetScopeKey,
            value: {
              kind: 'scoped-reset',
              before: latest.current.scopedEntry,
            },
          })
        } else if (currentSeries !== undefined) {
          setLocalEntry({
            scopeKey: targetScopeKey,
            value: { kind: 'cover', fromSeries: currentSeries, ...result },
          })
        }
      }
      void invalidateLibraryViews()
    } catch (err: unknown) {
      if (latest.current.scopeKey === targetScopeKey) {
        setFailureEntry({
          scopeKey: targetScopeKey,
          message: messageOf(err),
        })
      }
    } finally {
      inFlight.current.delete(targetSeriesId)
      setBusyBySeries((prev) => {
        if (!prev.has(targetSeriesId)) return prev
        const next = new Map(prev)
        next.delete(targetSeriesId)
        return next
      })
    }
  }

  return {
    busy,
    failure,
    clearFailure: () => {
      setFailureEntry((prev) =>
        prev?.scopeKey === scopeKey ? undefined : prev,
      )
    },
    previewCover,
    hasCustomCover,
    upload: (file) => {
      if (series === undefined) return
      void runCoverAction(series.id, scopeKey, libraryFiltered, 'upload', () =>
        uploadSeriesCover(series.id, file),
      )
    },
    reset: () => {
      if (series === undefined) return
      void runCoverAction(series.id, scopeKey, libraryFiltered, 'reset', () =>
        deleteSeriesCover(series.id),
      )
    },
  }
}
