import { onTestFinished } from 'vitest'
import { withoutAct } from './act'
import { eachFrame } from './motion'
import { beforeUnmount } from './mount'
import { watchDrawn } from './wait'

export interface SteadySnapshot<T> {
  readonly frame: number
  readonly value: T
}

export interface LayoutShiftEntry {
  readonly value: number
  readonly startTime: number
}

export interface LayoutShiftSummary {
  readonly total: number
  readonly entries: readonly LayoutShiftEntry[]
}

export interface SteadyRun<T> {
  readonly frames: readonly SteadySnapshot<T>[]
  readonly mutations: readonly string[]
  readonly shifts: LayoutShiftSummary
}

export interface LayoutShiftObserver {
  readonly summary: () => LayoutShiftSummary
  readonly stop: () => LayoutShiftSummary
}

export interface FrameWatch<T> {
  readonly seen: readonly T[]
  readonly frames: readonly SteadySnapshot<T>[]
  readonly stop: () => void
}

interface RawLayoutShiftEntry extends PerformanceEntry {
  readonly value?: number
  readonly hadRecentInput?: boolean
}

const ZERO_SHIFTS: LayoutShiftSummary = { total: 0, entries: [] }

/**
 * Watches Chromium's Layout Instability entries (`layout-shift`), ignoring
 * recent-input shifts and draining buffered entries on `summary` / `stop`.
 * Vitest Browser Mode runs inside an iframe where Chromium reports
 * `hadRecentInput: false` even after clicks, so callers testing intentional
 * click-induced insertions should pass `observeShifts: false` or start
 * observing after the click.
 */
export function observeLayoutShifts(options?: {
  readonly allowUnsupported?: boolean
}): LayoutShiftObserver {
  const supported =
    typeof PerformanceObserver !== 'undefined' &&
    PerformanceObserver.supportedEntryTypes?.includes('layout-shift')
  if (!supported) {
    if (options?.allowUnsupported) {
      return {
        summary: () => ZERO_SHIFTS,
        stop: () => ZERO_SHIFTS,
      }
    }
    throw new Error(
      'layout-shift PerformanceObserver is not supported in this browser',
    )
  }

  const entries: LayoutShiftEntry[] = []
  const record = (list: readonly PerformanceEntry[]) => {
    for (const entry of list) {
      const shift = entry as RawLayoutShiftEntry
      if (
        !shift.hadRecentInput &&
        typeof shift.value === 'number' &&
        shift.value > 0
      ) {
        entries.push({ value: shift.value, startTime: shift.startTime })
      }
    }
  }

  const observer = new PerformanceObserver((list) => record(list.getEntries()))
  observer.observe({ type: 'layout-shift', buffered: false })

  let active = true
  const summary = (): LayoutShiftSummary => {
    // Drain pending queued records so synchronous callers never miss the last frame's shift.
    if (active) record(observer.takeRecords())
    let total = 0
    for (const entry of entries) total += entry.value
    return { total, entries: [...entries] }
  }
  const stop = (): LayoutShiftSummary => {
    const result = summary()
    if (active) {
      active = false
      observer.disconnect()
    }
    return result
  }

  onTestFinished(() => {
    stop()
  })

  return { summary, stop }
}

/**
 * Samples `read` on each frame until `stop()` is called or the test unmounts.
 */
export function watchFrames<T>(
  read: () => T,
  options?: { readonly timing?: 'raf' | 'after-layout' },
): FrameWatch<T> {
  const seen: T[] = []
  const frames: SteadySnapshot<T>[] = []
  let active = true
  let frame = 0

  const sample = () => {
    if (!active) return
    const value = read()
    seen.push(value)
    frames.push({ frame, value })
    frame += 1
  }

  if (options?.timing === 'after-layout') {
    const stopEach = eachFrame(sample)
    const stop = () => {
      if (!active) return
      active = false
      stopEach()
    }
    return { seen, frames, stop }
  }

  let rafId = 0
  const tick = () => {
    if (!active) return
    sample()
    if (!active) return
    rafId = requestAnimationFrame(tick)
  }
  rafId = requestAnimationFrame(tick)
  const stop = () => {
    if (!active) return
    active = false
    cancelAnimationFrame(rafId)
  }
  beforeUnmount(stop)
  return { seen, frames, stop }
}

async function waitWithTimeout(
  promise: Promise<void>,
  timeoutMs: number,
): Promise<boolean> {
  let timer: ReturnType<typeof setTimeout> | undefined
  try {
    return await Promise.race([
      promise.then(() => true),
      new Promise<false>((resolve) => {
        timer = setTimeout(() => resolve(false), timeoutMs)
      }),
    ])
  } finally {
    if (timer !== undefined) clearTimeout(timer)
  }
}

/**
 * Runs `action` outside `act()`, sampling every frame, optional DOM mutations,
 * and unexpected layout shifts until `settled` holds for `quietFrames`.
 */
export async function whileSettling<T>(options: {
  readonly read: () => T
  readonly action: () => unknown | Promise<unknown>
  readonly settled: (latest: T) => boolean
  readonly mutation?: () => string
  readonly quietFrames?: number
  readonly timeoutMs?: number
  readonly label?: string
  readonly timing?: 'raf' | 'after-layout'
  readonly observeShifts?: boolean
}): Promise<SteadyRun<T>> {
  return withoutAct(async () => {
    const quietFrames = options.quietFrames ?? 5
    const timeoutMs = options.timeoutMs ?? 3000
    const label = options.label ?? 'whileSettling'
    const timing = options.timing ?? 'raf'

    let shiftObserver: LayoutShiftObserver | undefined
    let mutationWatcher: ReturnType<typeof watchDrawn> | undefined
    let stopAfterLayout: (() => void) | undefined
    let pendingFrame: (() => void) | undefined

    const nextFrame = () =>
      timing === 'after-layout'
        ? new Promise<void>((resolve) => {
            pendingFrame = resolve
          })
        : new Promise<void>((resolve) => {
            requestAnimationFrame(() => resolve())
          })

    const frames: SteadySnapshot<T>[] = []
    let mutations: string[] = []
    let shifts: LayoutShiftSummary = ZERO_SHIFTS

    try {
      shiftObserver =
        options.observeShifts !== false ? observeLayoutShifts() : undefined
      mutationWatcher = options.mutation
        ? watchDrawn(options.mutation)
        : undefined
      stopAfterLayout =
        timing === 'after-layout'
          ? eachFrame(() => {
              const resolve = pendingFrame
              pendingFrame = undefined
              resolve?.()
            })
          : undefined

      frames.push({ frame: 0, value: options.read() })
      await options.action()
      const deadline = performance.now() + timeoutMs
      let quiet = 0
      while (quiet < quietFrames) {
        const remaining = deadline - performance.now()
        if (remaining <= 0) break
        const ticked = await waitWithTimeout(nextFrame(), remaining)
        if (!ticked) break
        const value = options.read()
        frames.push({ frame: frames.length, value })
        quiet = options.settled(value) ? quiet + 1 : 0
      }
      if (quiet < quietFrames) {
        throw new Error(`${label}: did not settle within ${timeoutMs} ms`)
      }
      if (shiftObserver !== undefined) {
        // Layout-shift entries commit after ResizeObserver and paint, so flush one frame.
        await new Promise<void>((resolve) => {
          requestAnimationFrame(() => resolve())
        })
      }
    } finally {
      pendingFrame = undefined
      try {
        if (shiftObserver !== undefined) {
          shifts = shiftObserver.stop()
        }
        if (mutationWatcher !== undefined) {
          mutationWatcher.stop()
          mutations = [...mutationWatcher.seen]
        }
      } finally {
        stopAfterLayout?.()
      }
    }

    return { frames, mutations, shifts }
  })
}

export function expectNoLayoutShift(
  run: Pick<SteadyRun<unknown>, 'shifts'>,
  max = 0.001,
): void {
  if (run.shifts.total <= max) return
  const entries = run.shifts.entries
    .map(
      (entry) => `${entry.value.toFixed(4)} @ ${entry.startTime.toFixed(1)} ms`,
    )
    .join(', ')
  throw new Error(
    `expected layout shift <= ${max}, got ${run.shifts.total.toFixed(4)} (${entries || 'no entries'})`,
  )
}

function describeValue(value: unknown): string {
  try {
    return JSON.stringify(value) ?? String(value)
  } catch {
    return String(value)
  }
}

export function expectNoIntermediate<T>(
  run: Pick<SteadyRun<T>, 'frames' | 'mutations'>,
  forbidden: (frame: T) => boolean,
  label: string,
  forbiddenMutation?: (state: string) => boolean,
): void {
  const badFrame = run.frames.find(({ value }) => forbidden(value))
  if (badFrame !== undefined) {
    throw new Error(
      `${label}: observed forbidden frame #${badFrame.frame}: ${describeValue(badFrame.value)}`,
    )
  }
  if (forbiddenMutation !== undefined) {
    const badMutation = run.mutations.find(forbiddenMutation)
    if (badMutation !== undefined) {
      throw new Error(
        `${label}: observed forbidden DOM mutation: ${describeValue(badMutation)}`,
      )
    }
  }
}

export function expectMovesAtMost(
  values: readonly number[],
  max: number,
  label = 'moves',
): void {
  const transitions: string[] = []
  for (let i = 1; i < values.length; i += 1) {
    if (values[i] !== values[i - 1]) {
      transitions.push(`#${i}: ${values[i - 1]} -> ${values[i]}`)
    }
  }
  if (transitions.length <= max) return
  throw new Error(
    `${label}: expected at most ${max} moves, saw ${transitions.length} (${transitions.join(', ')}) [values: ${values.join(', ')}]`,
  )
}
