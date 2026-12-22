import { act } from 'react'
import { MemoryRouter, Route, Routes, useLocation } from 'react-router'
import { describe, expect, it, vi } from 'vitest'
import { FloatingSearchBar } from '../src/FloatingSearchBar'
import { mount } from './support/mount'

function locationProbe() {
  function Probe() {
    const { pathname, search } = useLocation()
    return <output data-testid="loc">{pathname + search}</output>
  }
  return <Probe />
}

describe('FloatingSearchBar', () => {
  it('applies --floating-search-top when top is set, keeps open on internal blur, and submits scoped queries', () => {
    const onClose = vi.fn()
    const host = mount(
      <MemoryRouter initialEntries={['/series/3?library=2']}>
        <Routes>
          <Route path="/" element={locationProbe()} />
          <Route
            path="*"
            element={
              <>
                <FloatingSearchBar
                  narrow={{ library: 2 }}
                  placeholder="Search Comics"
                  top={60}
                  onClose={onClose}
                />
                <button type="button" data-testid="outside">
                  Outside
                </button>
              </>
            }
          />
        </Routes>
      </MemoryRouter>,
    )

    const label = host.querySelector<HTMLLabelElement>(
      'label.search-box[data-floating]',
    )
    const input = label?.querySelector<HTMLInputElement>('input[type="search"]')
    if (!label || !input) throw new Error('expected floating search bar')

    expect(label.style.getPropertyValue('--floating-search-top')).toBe('60px')
    expect(document.activeElement).toBe(input)

    // Focus staying inside the label does not close it.
    act(() => {
      input.dispatchEvent(
        new FocusEvent('blur', { bubbles: true, relatedTarget: label }),
      )
    })
    expect(onClose).not.toHaveBeenCalled()

    // Typing and submitting navigates to /?library=2&q=... and closes.
    act(() => {
      Object.getOwnPropertyDescriptor(
        HTMLInputElement.prototype,
        'value',
      )?.set?.call(input, 'frieren')
      input.dispatchEvent(new Event('input', { bubbles: true }))
      input.form?.dispatchEvent(
        new Event('submit', { bubbles: true, cancelable: true }),
      )
    })
    expect(onClose).toHaveBeenCalledTimes(1)
    expect(host.querySelector('[data-testid="loc"]')?.textContent).toBe(
      '/?library=2&q=frieren',
    )
  })

  it('calls onClose only once on Escape, ignores IME Escape, and closes on empty submit', () => {
    const onClose = vi.fn()
    const host = mount(
      <MemoryRouter initialEntries={['/series/3']}>
        <FloatingSearchBar
          narrow={undefined}
          placeholder="Search every library"
          top={undefined}
          onClose={onClose}
        />
      </MemoryRouter>,
    )
    const input = host.querySelector<HTMLInputElement>('input[type="search"]')
    if (!input) throw new Error('expected search input')

    // Safari IME post-composition Escape (keyCode 229) is ignored.
    const imeEscape = new KeyboardEvent('keydown', {
      key: 'Escape',
      bubbles: true,
      cancelable: true,
    })
    Object.defineProperty(imeEscape, 'keyCode', { value: 229 })
    act(() => {
      input.dispatchEvent(imeEscape)
    })
    expect(onClose).not.toHaveBeenCalled()

    // Non-composing Escape blurs and calls onClose exactly once (not twice via blur).
    act(() => {
      input.dispatchEvent(
        new KeyboardEvent('keydown', {
          key: 'Escape',
          bubbles: true,
          cancelable: true,
        }),
      )
    })
    expect(onClose).toHaveBeenCalledTimes(1)

    // Empty submit closes without navigating.
    const onEmptyClose = vi.fn()
    const host2 = mount(
      <MemoryRouter initialEntries={['/series/3']}>
        <FloatingSearchBar
          narrow={undefined}
          placeholder="Search every library"
          top={undefined}
          onClose={onEmptyClose}
        />
      </MemoryRouter>,
    )
    const input2 = host2.querySelector<HTMLInputElement>('input[type="search"]')
    act(() => {
      input2?.form?.dispatchEvent(
        new Event('submit', { bubbles: true, cancelable: true }),
      )
    })
    expect(onEmptyClose).toHaveBeenCalledTimes(1)
  })
})
