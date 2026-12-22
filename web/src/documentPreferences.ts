import { createContext } from 'react'
import {
  type BrowsePrefs,
  browseModule,
  continueStripOf,
  coverSizeOf,
  keepsApart,
  loadBrowsePrefs,
} from './browseModule'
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
}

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
  return {
    ...libraryPresentation(prefs),
    theme: loadTheme(),
    locale: [language, script, region].filter(Boolean).join('-'),
  }
}

/** The browser's stores remain authoritative; Rust sees only this display slice. */
export function syncDocumentPreferences(): void {
  const json = JSON.stringify({
    version: 2,
    origin: location.origin,
    ...readDocumentPreferences(),
  })
  const value = btoa(json)
    .replaceAll('+', '-')
    .replaceAll('/', '_')
    .replace(/=+$/, '')
  const secure = location.protocol === 'https:' ? '; Secure' : ''
  try {
    // biome-ignore lint/suspicious/noDocumentCookie: Cookie Store is unavailable in some supported browsers.
    document.cookie = `taiyaku_display=${value}; Path=/; SameSite=Lax; Max-Age=31536000${secure}`
  } catch {
    // An unavailable cookie store leaves the next load on the ordinary SPA path.
  }
}
