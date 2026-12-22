import type { ReaderModule } from '../module'

/** Whether the other edition's page is drawn lined up with the read page. */
export interface PageMatchPrefs {
  enabled: boolean
}

/**
 * Governs drawing the other edition's page lined up with the read page's art:
 * the page a flip shows in One page, and the companion in Compare editions;
 * the read page never moves. Claims no keys, like `borrow`: decided once, not
 * mid-read. On by default: each edition fits its pages to its box on its own,
 * so without it the art jumps on every flip. Off, or with `prefetch` off (only
 * a page decoded before it is shown can wait for its measurement), nothing is
 * measured and nothing corrected. The design is
 * `docs/superpowers/specs/2026-12-21-page-matching-design.md`.
 */
export const pageMatchModule: ReaderModule<PageMatchPrefs> = {
  id: 'page-match',
  label: 'Page matching',
  defaults: { enabled: true },
}

/**
 * The note `Settings` shows under Page matching while `prefetch` is off,
 * where the setting does nothing whether ticked or not; none while it is on.
 */
export function pageMatchNote(prefetch: boolean): string | undefined {
  return prefetch
    ? undefined
    : 'Needs Prefetch, which is off, so both editions are drawn as they are.'
}
