/**
 * The two requests an administrator's choice of a volume's copy sends (copies
 * spec §7): the pick of a copy, and the drop of a pick, which hands its set
 * back to the automatic pick. Each derives the whole store before it answers,
 * so its answer carries the derive's report.
 */
import { sendJson } from './api'
import { type Derived, expectBody } from './config'

/** What a pick and its drop answer: the derive each ran. */
export interface PickAnswer {
  derive: Derived
}

/**
 * Picks the copy holding `sha256` for edition `edition` of work `work`
 * (`WorkCard.slug`, `EditionCard.key`), and drops the picks on that
 * edition's other copies. Named by the edition too, since one file's bytes
 * can be a copy in more than one place, and the edition is what tells the
 * server which copies are the others.
 */
export const pickCopy = (
  sha256: string,
  work: string,
  edition: string,
): Promise<PickAnswer> =>
  expectBody(
    sendJson<PickAnswer>(`/api/library/copies/${sha256}/pick`, 'POST', {
      work,
      edition,
    }),
  )

/** The first page of the copy whose bytes are `sha256`, as an administrator's tile. */
export const copyThumb = (sha256: string): string =>
  `/api/library/copies/${sha256}/thumb`

/** Drops the pick of `sha256`, so its set shows the copy the automatic pick chooses. */
export const unpickCopy = (sha256: string): Promise<PickAnswer> =>
  expectBody(
    sendJson<PickAnswer>(`/api/library/copies/${sha256}/pick`, 'DELETE'),
  )
