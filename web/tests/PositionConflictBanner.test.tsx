import { act } from 'react'
import { describe, expect, it, vi } from 'vitest'
import {
  type ConflictOfferCopy,
  PositionConflictBanner,
  type PositionConflictBannerProps,
} from '../src/PositionConflictBanner'
import { mount, rerender } from './support/mount'

function props(
  over: Partial<PositionConflictBannerProps> = {},
): PositionConflictBannerProps {
  return {
    offer: { kind: 'comic-page', page: 150 },
    chromeVisible: false,
    onAccept: () => undefined,
    onDismiss: () => undefined,
    ...over,
  }
}

describe('PositionConflictBanner', () => {
  it('announces itself as a status region and never as an alert', () => {
    const host = mount(<PositionConflictBanner {...props()} />)
    expect(host.querySelector('[role="status"]')).not.toBeNull()
    expect(host.querySelector('[role="alert"]')).toBeNull()
  })

  it.each<[ConflictOfferCopy, string]>([
    [{ kind: 'comic-page', page: 150 }, 'Continue from page 150'],
    [
      { kind: 'comic-page', page: 90, editionLabel: 'Japanese' },
      'Continue from page 90 (Japanese)',
    ],
    [
      { kind: 'comic-page', page: 90, editionLabel: '' },
      'Continue from page 90',
    ],
    [
      { kind: 'comic-page', page: 90, editionLabel: '   ' },
      'Continue from page 90',
    ],
    [{ kind: 'book-percent', percent: 75 }, 'Continue from 75%'],
    [
      { kind: 'book-percent', percent: 75, editionLabel: 'Japanese' },
      'Continue from 75% (Japanese)',
    ],
    [
      { kind: 'book-percent', percent: 75, editionLabel: '  ' },
      'Continue from 75%',
    ],
    [{ kind: 'other-edition', editionLabel: 'EPUB' }, 'Continue in EPUB'],
    [
      { kind: 'other-edition', editionLabel: '' },
      'Continue in another edition',
    ],
    [
      { kind: 'other-edition', editionLabel: '   ' },
      'Continue in another edition',
    ],
    [{ kind: 'finished' }, 'Finished on another device. Go to the last page'],
  ])('renders exact copy for %o', (offer, expected) => {
    const host = mount(<PositionConflictBanner {...props({ offer })} />)
    const buttons = [...host.querySelectorAll('button')]
    expect(buttons.map((b) => b.textContent)).toContain(expected)
  })

  it('calls onAccept, onDismiss via aria-label="Close", and fires onDrawn once mounted', () => {
    const onAccept = vi.fn()
    const onDismiss = vi.fn()
    const onDrawn = vi.fn()
    const host = mount(
      <PositionConflictBanner
        {...props({ onAccept, onDismiss, onDrawn, chromeVisible: false })}
      />,
    )
    expect(onDrawn).toHaveBeenCalledTimes(1)
    expect(
      host
        .querySelector('[role="status"]')
        ?.hasAttribute('data-chrome-visible'),
    ).toBe(false)

    rerender(
      <PositionConflictBanner
        {...props({ onAccept, onDismiss, onDrawn, chromeVisible: true })}
      />,
    )
    expect(onDrawn).toHaveBeenCalledTimes(1)
    expect(
      host
        .querySelector('[role="status"]')
        ?.hasAttribute('data-chrome-visible'),
    ).toBe(true)

    const accept = [...host.querySelectorAll('button')].find(
      (b) => b.textContent === 'Continue from page 150',
    )!
    const close = host.querySelector<HTMLButtonElement>(
      'button[aria-label="Close"]',
    )!
    expect(close).not.toBeNull()

    act(() => {
      accept.click()
    })
    expect(onAccept).toHaveBeenCalledTimes(1)
    expect(onDismiss).not.toHaveBeenCalled()

    act(() => {
      close.click()
    })
    expect(onDismiss).toHaveBeenCalledTimes(1)
  })
})
