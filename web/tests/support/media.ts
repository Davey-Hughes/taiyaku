import { cdp } from 'vitest/browser'

/**
 * Draws the page as if the system asked for `value` of the media feature
 * `name`, or as it does ask where `value` is empty, with no reduced motion
 * asked for either way. Each send over the DevTools session replaces all the
 * features the last one set, so one that named `name` alone would hand
 * motion back to the system, where it can be reduced.
 */
export const emulateMedia = (name: string, value: string) =>
  cdp().send('Emulation.setEmulatedMedia', {
    features: [
      { name: 'prefers-reduced-motion', value: 'no-preference' },
      { name, value },
    ],
  })
