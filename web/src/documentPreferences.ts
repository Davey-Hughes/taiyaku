import { createContext } from 'react'
import {
  type BrowsePrefs,
  browseModule,
  continueStripOf,
  coverSizeOf,
  keepsApart,
  loadBrowsePrefs,
} from './browseModule'
import { type CollapsedGroups, storedCollapse } from './sidebarGroups'
import { loadTheme, type ThemeChoice } from './theme'

type LibraryPresentation = Pick<
  BrowsePrefs,
  | 'coverSize'
  | 'showFullGridTitles'
  | 'seriesAndBooks'
  | 'continueStrip'
  | 'readingProgress'
  | 'panel'
  | 'alwaysShowAligned'
  | 'layout'
  | 'editionSelector'
>

export interface DocumentPresentation extends LibraryPresentation {
  theme: ThemeChoice
  locale: string
  /** The sidebar's collapsed groups: `sidebarGroups.ts`'s store, cut to fit. */
  collapsedGroups?: CollapsedGroups
}

/**
 * `document.rs`'s `from_cookie` refuses a longer value, and with it the
 * whole display slice, so the first page would lose every preference.
 */
const COOKIE_LENGTH = 768

/** The most collapsed groups, over every account, `document.rs` takes. */
const COOKIE_GROUPS = 64

/** The first `count` of `collapsed`'s groups, account by account. */
function firstGroups(
  collapsed: CollapsedGroups,
  count: number,
): CollapsedGroups | undefined {
  const slice: CollapsedGroups = {}
  let left = count
  for (const [account, groups] of Object.entries(collapsed)) {
    const taken = groups.slice(0, left)
    if (taken.length > 0) slice[account] = taken
    left -= taken.length
  }
  return Object.keys(slice).length > 0 ? slice : undefined
}

const groupCount = (collapsed: CollapsedGroups | undefined) =>
  Object.values(collapsed ?? {}).reduce((sum, groups) => sum + groups.length, 0)

const base64url = (json: string) =>
  btoa(json).replaceAll('+', '-').replaceAll('/', '_').replace(/=+$/, '')

export const DocumentPreferences = createContext<
  DocumentPresentation | undefined
>(undefined)

export function libraryPresentation(prefs: BrowsePrefs): LibraryPresentation {
  const defaults = browseModule.defaults
  return {
    coverSize: coverSizeOf(prefs),
    showFullGridTitles: prefs.showFullGridTitles === true,
    seriesAndBooks: keepsApart(prefs) ? 'apart' : 'together',
    continueStrip: continueStripOf(prefs.continueStrip),
    readingProgress:
      typeof prefs.readingProgress === 'boolean'
        ? prefs.readingProgress
        : defaults.readingProgress,
    panel:
      prefs.panel === 'off' || prefs.panel === 'on-select'
        ? prefs.panel
        : defaults.panel,
    alwaysShowAligned: prefs.alwaysShowAligned === true,
    layout: prefs.layout === 'table' ? 'table' : defaults.layout,
    editionSelector:
      typeof prefs.editionSelector === 'boolean'
        ? prefs.editionSelector
        : defaults.editionSelector,
  }
}

export function readDocumentPreferences(): DocumentPresentation {
  const { id, defaults } = browseModule
  const prefs = loadBrowsePrefs(id, defaults) as BrowsePrefs
  const { language, script, region } = new Intl.Locale(
    new Intl.Collator().resolvedOptions().locale,
  )
  const collapsedGroups = firstGroups(storedCollapse(), COOKIE_GROUPS)
  return {
    ...libraryPresentation(prefs),
    theme: loadTheme(),
    locale: [language, script, region].filter(Boolean).join('-'),
    ...(collapsedGroups === undefined ? {} : { collapsedGroups }),
  }
}

/** The browser's stores remain authoritative; Rust sees only this display slice. */
export function syncDocumentPreferences(): void {
  const { collapsedGroups, ...presentation } = readDocumentPreferences()
  const valueWith = (count: number) => {
    const slice = firstGroups(collapsedGroups ?? {}, count)
    return base64url(
      JSON.stringify({
        version: 2,
        origin: location.origin,
        ...presentation,
        ...(slice === undefined ? {} : { collapsedGroups: slice }),
      }),
    )
  }
  // Collapsed groups are dropped from the end until the value fits: a group
  // left out draws open on the first page and closes on hydration.
  let count = groupCount(collapsedGroups)
  let value = valueWith(count)
  while (value.length > COOKIE_LENGTH && count > 0) {
    count -= 1
    value = valueWith(count)
  }
  const secure = location.protocol === 'https:' ? '; Secure' : ''
  try {
    // biome-ignore lint/suspicious/noDocumentCookie: Cookie Store is unavailable in some supported browsers.
    document.cookie = `taiyaku_display=${value}; Path=/; SameSite=Lax; Max-Age=31536000${secure}`
  } catch {
    // An unavailable cookie store leaves the next load on the ordinary SPA path.
  }
}
