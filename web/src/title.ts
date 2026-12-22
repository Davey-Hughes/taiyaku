/**
 * What a browser tab, its history and a screen reader's page announcement
 * call a screen (O173).
 *
 * **Every routed screen calls `useDocumentTitle`, so none restores the title
 * it replaced when it unmounts**: the screen that mounts next sets its own.
 * A screen that stopped calling it would keep the last screen's name, which
 * each screen's own test catches by setting a stale title before it mounts.
 * The reader's panels — Account among them — set none: the reader's title
 * stays while one is open.
 */
import { useEffect } from 'react'
import { tryLabel } from './tryLabel'

/** The app's name, which ends every title. `index.html` carries it alone. */
export const APP_NAME = 'taiyaku'

/**
 * `name` and then the app's name, or the app's name alone before `name` is known.
 *
 * A try server's name goes before both, in brackets, so its tab can be told
 * from another branch's: first, because a narrow tab cuts the end.
 */
export function documentTitle(name: string | undefined): string {
  const title =
    name === undefined || name === '' ? APP_NAME : `${name} — ${APP_NAME}`
  const server = tryLabel()
  return server === '' ? title : `[${server}] ${title}`
}

/** Sets `document.title` to `documentTitle(name)`, and again whenever `name` changes. */
export function useDocumentTitle(
  name: string | undefined,
  enabled = true,
): void {
  useEffect(() => {
    if (enabled) document.title = documentTitle(name)
  }, [name, enabled])
}
