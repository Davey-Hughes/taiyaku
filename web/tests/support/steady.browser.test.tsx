import { useState } from 'react'
import { describe, expect, it } from 'vitest'
import { frames } from './motion'
import { mount, rerender, unmount } from './mount'
import {
  expectMovesAtMost,
  expectNoIntermediate,
  expectNoLayoutShift,
  observeLayoutShifts,
  watchFrames,
  whileSettling,
} from './steady'

describe('steady', () => {
  function ShiftFixture({
    inserted,
    reserved,
  }: {
    inserted: boolean
    reserved?: boolean
  }) {
    return (
      <div style={{ width: 320 }}>
        {reserved ? (
          <div style={{ height: 40 }}>{inserted ? 'Banner' : null}</div>
        ) : inserted ? (
          <div style={{ height: 40 }}>Banner</div>
        ) : null}
        <p data-testid="tracked" style={{ margin: 0, height: 48 }}>
          Tracked content
        </p>
      </div>
    )
  }

  function BounceFixture({
    onAction,
  }: {
    onAction: (trigger: () => void) => void
  }) {
    const [phase, setPhase] = useState<'settled' | 'bouncing'>('settled')
    const start = () => {
      setPhase('bouncing')
      requestAnimationFrame(() => {
        setPhase('settled')
      })
    }
    onAction(start)
    return <p data-testid="phase">{phase}</p>
  }

  it('detects an unexpected layout shift when a 40px block inserts above tracked content, and passes when no shift occurs', async () => {
    const shiftHost = mount(<ShiftFixture inserted={false} />)
    await frames(2)

    const shiftRun = observeLayoutShifts()
    rerender(<ShiftFixture inserted={true} />)
    await frames(2)
    const shifted = shiftRun.stop()

    expect(shifted.total).toBeGreaterThan(0.001)
    expect(shifted.entries.length).toBeGreaterThan(0)
    expect(() => expectNoLayoutShift({ shifts: shifted })).toThrow(
      /layout shift/,
    )
    unmount(shiftHost)

    mount(<ShiftFixture inserted={false} reserved={true} />)
    await frames(2)

    const steadyRun = observeLayoutShifts()
    rerender(<ShiftFixture inserted={true} reserved={true} />)
    await frames(2)
    const steady = steadyRun.stop()

    expect(steady.total).toBe(0)
    expect(steady.entries).toEqual([])
    expect(() => expectNoLayoutShift({ shifts: steady })).not.toThrow()
  })

  it('ignores hadRecentInput: true entries, drains takeRecords(), and handles unsupported layout-shift', () => {
    const OriginalObserver = globalThis.PerformanceObserver
    interface FakeShiftEntry {
      readonly entryType: string
      readonly name: string
      readonly startTime: number
      readonly duration: number
      readonly value: number
      readonly hadRecentInput: boolean
    }
    const shiftEntry = (
      value: number,
      hadRecentInput: boolean,
      startTime: number,
    ): FakeShiftEntry => ({
      entryType: 'layout-shift',
      name: 'layout-shift',
      startTime,
      duration: 0,
      value,
      hadRecentInput,
    })

    let supported: readonly string[] = ['layout-shift']
    let lastObserveOptions: PerformanceObserverInit | undefined
    let activeCallback: PerformanceObserverCallback | undefined
    let pendingRecords: FakeShiftEntry[] = []
    let disconnected = false

    class FakePerformanceObserver {
      static get supportedEntryTypes() {
        return supported
      }
      constructor(callback: PerformanceObserverCallback) {
        activeCallback = callback
      }
      observe(options?: PerformanceObserverInit) {
        lastObserveOptions = options
      }
      takeRecords() {
        const drained = pendingRecords
        pendingRecords = []
        return drained as unknown as PerformanceEntryList
      }
      disconnect() {
        disconnected = true
      }
    }

    globalThis.PerformanceObserver =
      FakePerformanceObserver as unknown as typeof PerformanceObserver
    try {
      const obs = observeLayoutShifts()
      expect(lastObserveOptions).toEqual({
        type: 'layout-shift',
        buffered: false,
      })

      activeCallback?.(
        {
          getEntries: () =>
            [
              shiftEntry(0.08, true, 100),
              shiftEntry(0, false, 110),
            ] as unknown as PerformanceEntryList,
        } as PerformanceObserverEntryList,
        {} as PerformanceObserver,
      )
      pendingRecords.push(shiftEntry(0.04, true, 120))
      const afterRecent = obs.summary()
      expect(afterRecent).toEqual({ total: 0, entries: [] })
      expectNoLayoutShift({ shifts: afterRecent })

      activeCallback?.(
        {
          getEntries: () =>
            [shiftEntry(0.025, false, 200)] as unknown as PerformanceEntryList,
        } as PerformanceObserverEntryList,
        {} as PerformanceObserver,
      )
      pendingRecords.push(shiftEntry(0.035, false, 250))

      const finalShifts = obs.stop()
      expect(disconnected).toBe(true)
      expect(finalShifts.total).toBeCloseTo(0.06, 6)
      expect(finalShifts.entries).toEqual([
        { value: 0.025, startTime: 200 },
        { value: 0.035, startTime: 250 },
      ])
      expect(obs.summary()).toEqual(finalShifts)
      expect(() => expectNoLayoutShift({ shifts: finalShifts })).toThrow(
        /0\.0600.*0\.0250 @ 200\.0 ms.*0\.0350 @ 250\.0 ms/,
      )

      supported = ['mark']
      expect(() => observeLayoutShifts()).toThrow(
        'layout-shift PerformanceObserver is not supported in this browser',
      )
      const noop = observeLayoutShifts({ allowUnsupported: true })
      expect(noop.summary()).toEqual({ total: 0, entries: [] })
      expect(noop.stop()).toEqual({ total: 0, entries: [] })
    } finally {
      globalThis.PerformanceObserver = OriginalObserver
    }
  })

  it('captures every animation frame and stops cleanly when stop() is called', async () => {
    for (const timing of ['raf', 'after-layout'] as const) {
      let calls = 0
      const watch = watchFrames(
        () => {
          calls += 1
          return calls
        },
        { timing },
      )
      await frames(3)
      watch.stop()
      watch.stop()

      const atStop = watch.seen.length
      expect(atStop).toBeGreaterThanOrEqual(2)
      expect(calls).toBe(atStop)
      expect(watch.frames).toEqual(
        watch.seen.map((value, frame) => ({ frame, value })),
      )

      await frames(3)
      expect(watch.seen.length).toBe(atStop)
      expect(calls).toBe(atStop)
    }
  })

  it('captures a sub-frame transient DOM state via mutation watcher even when cleared before the next rAF', async () => {
    const host = mount(<div data-testid="inbox">initial</div>)
    const inbox = host.querySelector('[data-testid="inbox"]') as HTMLElement

    const run = await whileSettling({
      read: () => inbox.textContent ?? '',
      mutation: () => inbox.textContent ?? '',
      settled: (latest) => latest === '3 open',
      action: async () => {
        inbox.textContent = '0 open'
        await Promise.resolve()
        inbox.textContent = '3 open'
      },
      label: 'proposals inbox',
    })

    expect(run.frames.some((f) => f.value === '0 open')).toBe(false)
    expect(run.mutations).toContain('0 open')
    expect(run.mutations).toContain('3 open')
    expectNoLayoutShift(run)
    expect(() =>
      expectNoIntermediate(run, (v) => v === '0 open', 'proposals inbox'),
    ).not.toThrow()
    expect(() =>
      expectNoIntermediate(
        run,
        (v) => v === '0 open',
        'proposals inbox',
        (state) => state === '0 open',
      ),
    ).toThrow(/proposals inbox.*0 open/)
  })

  it('whileSettling waits for quietFrames consecutive settled frames outside act, and throws naming label on timeout', async () => {
    let triggerBounce: () => void = () => {}
    const host = mount(
      <BounceFixture
        onAction={(trigger) => {
          triggerBounce = trigger
        }}
      />,
    )
    const phaseEl = () =>
      (host.querySelector('[data-testid="phase"]') as HTMLElement)
        .textContent ?? ''

    const actFlags: boolean[] = []
    const run = await whileSettling({
      read: () => {
        actFlags.push(globalThis.IS_REACT_ACT_ENVIRONMENT)
        return phaseEl()
      },
      action: () => {
        actFlags.push(globalThis.IS_REACT_ACT_ENVIRONMENT)
        requestAnimationFrame(() => triggerBounce())
      },
      settled: (latest) => {
        actFlags.push(globalThis.IS_REACT_ACT_ENVIRONMENT)
        return latest === 'settled'
      },
      quietFrames: 4,
      timing: 'after-layout',
      observeShifts: false,
      label: 'bounce-check',
    })

    expect(actFlags.length).toBeGreaterThan(0)
    expect(actFlags.every((flag) => flag === false)).toBe(true)
    expect(globalThis.IS_REACT_ACT_ENVIRONMENT).toBe(true)
    expect(run.shifts).toEqual({ total: 0, entries: [] })
    expect(run.frames.some((f) => f.value === 'bouncing')).toBe(true)
    expect(run.frames.slice(-4).every((f) => f.value === 'settled')).toBe(true)
    expect(() =>
      expectNoIntermediate(
        run,
        (value) => value === 'bouncing',
        'bounce-check',
      ),
    ).toThrow(/bounce-check.*bouncing/)

    await expect(
      whileSettling({
        read: () => 'busy',
        action: () => {},
        settled: () => false,
        quietFrames: 3,
        timeoutMs: 40,
        label: 'never-ready',
      }),
    ).rejects.toThrow('never-ready: did not settle within 40 ms')
    expect(globalThis.IS_REACT_ACT_ENVIRONMENT).toBe(true)
  })

  it('expectMovesAtMost counts distinct value transitions and fails with a clear diff when exceeded', () => {
    expect(() => expectMovesAtMost([10, 10, 20, 20], 1, 'top')).not.toThrow()
    expect(() => expectMovesAtMost([10, 20, 10, 30], 1, 'top')).toThrow(
      /top.*1.*3.*10 -> 20.*20 -> 10.*10 -> 30/,
    )
  })

  it('stops shift, mutation, and frame observers when frame-0 read() or mutation() teardown throws', async () => {
    const OriginalObserver = globalThis.PerformanceObserver
    let disconnected = false
    class TrackingObserver {
      static get supportedEntryTypes() {
        return ['layout-shift']
      }
      observe() {}
      takeRecords() {
        return [] as unknown as PerformanceEntryList
      }
      disconnect() {
        disconnected = true
      }
    }

    const host = mount(<div data-testid="box">before</div>)
    const box = host.querySelector('[data-testid="box"]') as HTMLElement
    const childrenBefore = document.body.children.length

    globalThis.PerformanceObserver =
      TrackingObserver as unknown as typeof PerformanceObserver
    try {
      let mutationCalls = 0
      await expect(
        whileSettling({
          read: () => {
            throw new Error('boom at frame 0')
          },
          action: () => {},
          settled: () => true,
          mutation: () => {
            mutationCalls += 1
            return box.textContent ?? ''
          },
          timing: 'after-layout',
        }),
      ).rejects.toThrow('boom at frame 0')

      expect(disconnected).toBe(true)
      expect(document.body.children.length).toBe(childrenBefore)
      const callsAfterThrow = mutationCalls
      box.textContent = 'after'
      await frames(1)
      expect(mutationCalls).toBe(callsAfterThrow)

      disconnected = false
      let failMutation = false
      await expect(
        whileSettling({
          read: () => 'ok',
          action: () => {
            failMutation = true
          },
          settled: () => true,
          quietFrames: 1,
          mutation: () => {
            if (failMutation) throw new Error('mutation teardown boom')
            return 'ok'
          },
        }),
      ).rejects.toThrow('mutation teardown boom')

      expect(disconnected).toBe(true)

      disconnected = false
      await expect(
        whileSettling({
          read: () => 'ok',
          action: () => {},
          settled: () => true,
          mutation: () => {
            throw new Error('initial mutation boom')
          },
        }),
      ).rejects.toThrow('initial mutation boom')

      expect(disconnected).toBe(true)
    } finally {
      globalThis.PerformanceObserver = OriginalObserver
    }
  })
})
