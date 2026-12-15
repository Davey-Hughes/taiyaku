import { act } from 'react'
import { describe, expect, it, vi } from 'vitest'
import { ReadAloudPanel } from '../src/ReadAloudPanel'
import { typeInto } from './support/input'
import { mount, rerender } from './support/mount'

type Props = Parameters<typeof ReadAloudPanel>[0]

function panel(over: Partial<Props> = {}) {
  return (
    <ReadAloudPanel
      reading={false}
      rate={1}
      onPlay={vi.fn()}
      onStop={vi.fn()}
      onRate={vi.fn()}
      onClose={vi.fn()}
      {...over}
    />
  )
}

const named = (host: HTMLElement, name: string) => {
  const button = [...host.querySelectorAll('button')].find(
    (b) => b.textContent === name,
  )
  if (!button) throw new Error(`no button named ${name}`)
  return button
}

const slider = (host: HTMLElement) => {
  const input = host.querySelector<HTMLInputElement>('input[type="range"]')
  if (!input) throw new Error('no speed slider')
  return input
}

describe('ReadAloudPanel', () => {
  it('offers Play while nothing is read, and Stop while it is', () => {
    const onPlay = vi.fn()
    const onStop = vi.fn()
    const host = mount(panel({ onPlay, onStop }))
    expect(
      host.querySelector('[role="dialog"]')?.getAttribute('aria-label'),
    ).toBe('Read aloud')
    act(() => named(host, 'Play').click())
    expect(onPlay).toHaveBeenCalledTimes(1)
    expect(onStop).not.toHaveBeenCalled()

    rerender(panel({ reading: true, onPlay, onStop }))
    expect(
      [...host.querySelectorAll('button')].map((b) => b.textContent),
    ).not.toContain('Play')
    act(() => named(host, 'Stop').click())
    expect(onStop).toHaveBeenCalledTimes(1)
    expect(onPlay).toHaveBeenCalledTimes(1)
  })

  it('sets the speed from half to twice the voice’s own, in quarters, shown as a multiple', async () => {
    const onRate = vi.fn()
    const host = mount(panel({ onRate }))
    const input = slider(host)
    expect([input.min, input.max, input.step]).toEqual(['0.5', '2', '0.25'])
    expect(input.labels?.[0]?.textContent).toBe('Speed')
    expect(host.querySelector('output')?.textContent).toBe('1×')
    await typeInto(input, '1.5')
    expect(onRate).toHaveBeenCalledWith(1.5)

    rerender(panel({ rate: 1.5, onRate }))
    expect(slider(host).value).toBe('1.5')
    expect(host.querySelector('output')?.textContent).toBe('1.5×')
    expect(slider(host).getAttribute('aria-valuetext')).toBe('1.5 times')
  })

  it('shows a speed set past its ends at the end it is read at', () => {
    const host = mount(panel({ rate: 5 }))
    expect(slider(host).value).toBe('2')
    expect(host.querySelector('output')?.textContent).toBe('2×')
  })

  it.each([Number.NaN, Number.POSITIVE_INFINITY, 'fast' as unknown as number])(
    'falls back to the default speed when stored rate is %s',
    (rate) => {
      const host = mount(panel({ rate }))
      expect(slider(host).value).toBe('1')
      expect(host.querySelector('output')?.textContent).toBe('1×')
      expect(slider(host).getAttribute('aria-valuetext')).toBe('1 times')
    },
  )

  it('closes by its Close button', () => {
    const onClose = vi.fn()
    const host = mount(panel({ onClose }))
    act(() => named(host, 'Close').click())
    expect(onClose).toHaveBeenCalledTimes(1)
  })
})
