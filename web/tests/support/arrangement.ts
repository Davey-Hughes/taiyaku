import type { ArrangementItem } from '../../src/arrangement'

/**
 * Libraries `ids` each at the top level, in that order: the arrangement a
 * status answers beside libraries listed in that order with no group.
 */
export const topLevel = (...ids: number[]): ArrangementItem[] =>
  ids.map((id) => ({ kind: 'library', id }))
