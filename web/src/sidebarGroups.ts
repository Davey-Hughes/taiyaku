/**
 * Which of an account's library groups are collapsed in the sidebar, kept in
 * this browser alone (the library groups spec's "Sidebar",
 * `docs/superpowers/specs/2026-12-18-library-groups-design.md`). Keyed by
 * account as well as group: group ids are per account, so two accounts
 * signed in on one browser each have a group 1.
 */
import { useCallback, useContext, useMemo, useState } from 'react'
import {
  DocumentPreferences,
  syncDocumentPreferences,
} from './documentPreferences'
import { loadPrefs, savePrefs } from './prefs'
import { useDocumentPaint } from './shell'

export const COLLAPSE_PREF_ID = 'sidebar-groups'

/** The collapsed group ids of each account, by the account's id. */
export type CollapsedGroups = Record<string, number[]>

const NONE: ReadonlySet<number> = new Set()

const keyOf = (account: number) => String(account)

/**
 * The store as written, every account's list kept and anything else
 * dropped: a value this module did not write draws nothing collapsed rather
 * than breaking the sidebar.
 */
export function storedCollapse(): CollapsedGroups {
  const stored = loadPrefs<Record<string, unknown>>(COLLAPSE_PREF_ID, {})
  const kept: CollapsedGroups = {}
  for (const [account, groups] of Object.entries(stored)) {
    if (Array.isArray(groups))
      kept[account] = groups.filter((id) => Number.isSafeInteger(id))
  }
  return kept
}

export function collapsedGroups(account: number): ReadonlySet<number> {
  return new Set(storedCollapse()[keyOf(account)] ?? [])
}

/**
 * Stores `group` as collapsed or not for `account`, then mirrors the store
 * into the display cookie, which the next first page is drawn from.
 */
export function setGroupCollapsed(
  account: number,
  group: number,
  collapsed: boolean,
): void {
  const { [keyOf(account)]: was = [], ...others } = storedCollapse()
  const groups = was.filter((id) => id !== group)
  if (collapsed) groups.push(group)
  savePrefs(
    COLLAPSE_PREF_ID,
    groups.length > 0 ? { ...others, [keyOf(account)]: groups } : others,
  )
  syncDocumentPreferences()
}

/**
 * `account`'s collapsed groups, and a toggle for one. A server-rendered
 * first page and its hydration draw the display cookie's slice, which is
 * all the server sees, as `Shell.tsx` draws the browse presentation; the
 * store takes over once hydrated. With no account known nothing is stored,
 * and a toggle lasts as long as the sidebar.
 */
export function useCollapsedGroups(
  account: number | undefined,
): [ReadonlySet<number>, (group: number) => void] {
  const documentPaint = useDocumentPaint()
  const presentation = useContext(DocumentPreferences)
  const read = (account: number | undefined) =>
    account === undefined || typeof window === 'undefined'
      ? NONE
      : collapsedGroups(account)
  const [live, setLive] = useState(() => ({ account, groups: read(account) }))
  let current = live
  if (live.account !== account) {
    current = { account, groups: read(account) }
    setLive(current)
  }
  const seeded =
    account === undefined
      ? undefined
      : presentation?.collapsedGroups?.[keyOf(account)]
  const first = useMemo(() => new Set(seeded ?? []), [seeded])
  const shown = current.groups
  const toggle = useCallback(
    (group: number) => {
      const groups = new Set(shown)
      const collapsed = !groups.has(group)
      if (collapsed) groups.add(group)
      else groups.delete(group)
      if (account !== undefined) setGroupCollapsed(account, group, collapsed)
      setLive({ account, groups })
    },
    [account, shown],
  )
  return [documentPaint ? first : shown, toggle]
}
