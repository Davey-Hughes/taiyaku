import { act } from 'react'
import { describe, expect, it, vi } from 'vitest'
import { KeptNotesNotice } from '../src/KeptNotesNotice'
import { mount, rerender } from './support/mount'

const said = 'A note could not be saved.'

describe('KeptNotesNotice', () => {
  it('says what it is given as a status', () => {
    const host = mount(
      <KeptNotesNotice said={said} chromeVisible onDismiss={() => undefined} />,
    )
    expect(host.querySelector('[role="status"] > span')?.textContent).toBe(said)
  })

  it('is marked while the reader’s bars are shown, and not while they are hidden', () => {
    const drawn = (chromeVisible: boolean) => (
      <KeptNotesNotice
        said={said}
        chromeVisible={chromeVisible}
        onDismiss={() => undefined}
      />
    )
    const host = mount(drawn(true))
    const marked = () =>
      host.querySelector('[role="status"]')?.hasAttribute('data-chrome-visible')
    expect(marked()).toBe(true)
    rerender(drawn(false))
    expect(marked()).toBe(false)
  })

  it('goes by its Close button', () => {
    const onDismiss = vi.fn()
    const host = mount(
      <KeptNotesNotice said={said} chromeVisible onDismiss={onDismiss} />,
    )
    const close = host.querySelector<HTMLElement>('[aria-label="Close"]')
    expect(onDismiss).not.toHaveBeenCalled()
    act(() => close?.click())
    expect(onDismiss).toHaveBeenCalledOnce()
  })
})
