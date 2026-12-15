import { useCallback, useEffect, useRef, useState } from 'react'

export interface FullscreenElement {
  requestFullscreen?: () => Promise<void> | void
  webkitRequestFullscreen?: () => Promise<void> | void
}

export interface FullscreenDoc {
  fullscreenEnabled?: boolean
  webkitFullscreenEnabled?: boolean
  fullscreenElement?: object | null
  webkitFullscreenElement?: object | null
  exitFullscreen?: () => Promise<void> | void
  webkitExitFullscreen?: () => Promise<void> | void
  documentElement?: FullscreenElement | null
}

export interface FullscreenState {
  supported: boolean
  active: boolean
  toggle: () => void
}

function defaultDoc(): FullscreenDoc | undefined {
  return typeof document === 'undefined' ? undefined : document
}

function ignoreRejection(call: () => Promise<void> | void): void {
  try {
    Promise.resolve(call()).catch(() => undefined)
  } catch {
    // Browsers may reject or throw synchronously when fullscreen is disallowed.
  }
}

function requestCall(
  doc: FullscreenDoc | undefined,
): (() => Promise<void> | void) | undefined {
  const el = doc?.documentElement
  if (!doc || !el) return undefined
  const standard = el.requestFullscreen
  if (doc.fullscreenEnabled && typeof standard === 'function') {
    return () => standard.call(el)
  }
  const webkit = el.webkitRequestFullscreen
  if (doc.webkitFullscreenEnabled && typeof webkit === 'function') {
    return () => webkit.call(el)
  }
  return undefined
}

/** Whether the browser allows entering fullscreen on `documentElement`. */
export function canFullscreen(
  doc: FullscreenDoc | undefined = defaultDoc(),
): boolean {
  return requestCall(doc) !== undefined
}

/** Whether any element in `doc` is currently fullscreen. */
export function isFullscreen(
  doc: FullscreenDoc | undefined = defaultDoc(),
): boolean {
  return Boolean(fullscreenElement(doc))
}

function fullscreenElement(doc: FullscreenDoc | undefined) {
  return doc?.fullscreenElement ?? doc?.webkitFullscreenElement
}

/** Exit fullscreen if `doc` is currently fullscreen, swallowing rejections. */
export function exitFullscreen(
  doc: FullscreenDoc | undefined = defaultDoc(),
): void {
  if (!doc || !isFullscreen(doc)) return
  const exit =
    typeof doc.exitFullscreen === 'function'
      ? doc.exitFullscreen
      : doc.webkitExitFullscreen
  if (typeof exit === 'function') ignoreRejection(() => exit.call(doc))
}

/** Toggle fullscreen on `doc.documentElement` when supported, swallowing rejections. */
export function toggleFullscreen(
  doc: FullscreenDoc | undefined = defaultDoc(),
): void {
  if (!doc) return
  if (isFullscreen(doc)) {
    exitFullscreen(doc)
    return
  }
  const request = requestCall(doc)
  if (request) ignoreRejection(request)
}

let entrySequence = 0
let activeEntry: number | undefined
let pendingLegacyEntry: (() => void) | undefined

function releaseEntryIfInactive() {
  if (fullscreenElement(document) === document.documentElement) return
  activeEntry = undefined
  document.removeEventListener('fullscreenchange', releaseEntryIfInactive)
  document.removeEventListener('webkitfullscreenchange', releaseEntryIfInactive)
}

function enterReaderFullscreen(
  request: () => Promise<void> | void,
  leftBeforeEntry: () => boolean,
  settled: () => void,
): void {
  const target = document.documentElement
  const entry = ++entrySequence

  function finish() {
    if (pendingLegacyEntry === finish) {
      pendingLegacyEntry = undefined
      document.removeEventListener('fullscreenchange', complete)
      document.removeEventListener('webkitfullscreenchange', complete)
      document.removeEventListener('fullscreenerror', finish)
      document.removeEventListener('webkitfullscreenerror', finish)
    }
    settled()
  }

  function complete() {
    finish()
    // Readers share the same root; a late result must not exit a newer
    // session while it is still active.
    if (fullscreenElement(document) !== target) return
    if (activeEntry !== undefined && entry < activeEntry) return
    activeEntry = entry
    document.addEventListener('fullscreenchange', releaseEntryIfInactive)
    document.addEventListener('webkitfullscreenchange', releaseEntryIfInactive)
    if (leftBeforeEntry()) exitFullscreen()
  }

  if (activeEntry !== undefined) releaseEntryIfInactive()
  try {
    const result = request()
    if (result) {
      void Promise.resolve(result).then(complete, finish)
    } else if (fullscreenElement(document) === target) {
      complete()
    } else {
      // Legacy WebKit has no promise to observe. Its next change or error
      // ends this attempt, even if the element that enters is another one.
      pendingLegacyEntry = finish
      document.addEventListener('fullscreenchange', complete)
      document.addEventListener('webkitfullscreenchange', complete)
      document.addEventListener('fullscreenerror', finish)
      document.addEventListener('webkitfullscreenerror', finish)
    }
  } catch {
    finish()
  }
}

/**
 * Tracks browser fullscreen state via `fullscreenchange` /
 * `webkitfullscreenchange` and exits fullscreen when the caller unmounts.
 */
export function useFullscreen(): FullscreenState {
  const supported = canFullscreen()
  const [active, setActive] = useState(() => isFullscreen())
  const toggleRef = useRef<() => void>(() => {})
  const toggle = useCallback(() => toggleRef.current(), [])

  useEffect(() => {
    let leftBeforeEntry = false
    let entering = false
    toggleRef.current = () => {
      if (isFullscreen()) {
        exitFullscreen()
        return
      }
      // A second void request would make the first one's events ambiguous.
      if (entering || pendingLegacyEntry) return
      const request = requestCall(document)
      if (!request) return
      entering = true
      enterReaderFullscreen(
        request,
        () => leftBeforeEntry,
        () => {
          entering = false
        },
      )
    }
    const sync = () => {
      const active = isFullscreen()
      if (active) entering = false
      setActive(active)
    }
    const onEscape = (event: KeyboardEvent) => {
      if (event.key !== 'Escape' || !isFullscreen()) return
      // Local controls can consume Escape before it bubbles to the reader.
      event.preventDefault()
      event.stopImmediatePropagation()
      exitFullscreen()
    }
    sync()
    document.addEventListener('fullscreenchange', sync)
    document.addEventListener('webkitfullscreenchange', sync)
    window.addEventListener('keydown', onEscape, true)
    return () => {
      document.removeEventListener('fullscreenchange', sync)
      document.removeEventListener('webkitfullscreenchange', sync)
      window.removeEventListener('keydown', onEscape, true)
      toggleRef.current = () => {}
      leftBeforeEntry = fullscreenElement(document) !== document.documentElement
      if (!leftBeforeEntry) exitFullscreen()
    }
  }, [])

  return { supported, active, toggle }
}
