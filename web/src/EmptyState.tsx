/**
 * The screens someone sees on their first run — spec C1 §8.
 *
 * **Three of §8's five, and the other two are elsewhere by their own nature.**
 * "A series with no cover" is a per-tile placeholder rather than a screen, so it
 * lives in `Cover.tsx` beside the `<img>` it replaces; "a work whose members
 * are missing from disk" is treated per-work (`browse::missing_by_edition`,
 * `EditionCard.missing`, and `library.ts`'s `unreadable`), withholding the
 * reader link and the download wherever a `WorkCard` renders, rather than as
 * an `EmptyKind` in this catalogue.
 *
 * **None of them is a `null` return.** "No library" and "a library, its
 * directories not yet scanned" are told apart by `/api/library/status` and by
 * nothing else: `/api/library/series` answers `{ series: [], unfiled: [] }` in
 * both states, which is correct of it and useless here. The difference is
 * between "you have no library" and "your library has not been read yet", and
 * the person seeing it can act on exactly one of those. A library's page asks
 * the same of its own library, and a library the status does not list is a
 * third thing again (`no-library`): there is nothing to scan, and nothing this
 * account can do about it.
 *
 * **An account granted no library is a fourth (`no-grant`).** The status lists
 * no library for it either, and says `restricted`. It is not told "No library
 * yet", which sends someone to make a library on a server that may hold
 * several: what it lacks is a grant, which an administrator makes in
 * Configuration → Users.
 *
 * **Three more for the proposals inbox — spec C3 §3 — split on that same
 * rule.** An inbox that draws nothing is three different situations, and the
 * person seeing it can act on exactly one of each: `inbox-clear` is "there is
 * nothing to answer", `inbox-weak-hidden` is "there may be something and the
 * score threshold is holding it back", and `kind-answered` is "this one kind
 * is answered out and the others are still waiting". Collapsing the second
 * into the first would tell somebody their work was finished while the
 * control that would show them otherwise sat unpressed above the message.
 *
 * **And three for the inbox's other two states (O72), on the same split.**
 * With `accepted` or `dismissed` selected an empty list is again three
 * situations: nothing has been decided that way (`decided-none`), something
 * may have been and the threshold is hiding it (`decided-weak-hidden`), or
 * this one kind holds none of them while others do (`decided-kind-none`).
 * They are kinds of their own rather than the three above with a flag,
 * because every sentence above is about proposals *waiting on a decision*,
 * and a decided list saying "nothing to answer" would be telling somebody
 * looking for a dismissal that there was nothing left to decide.
 *
 * **None of them draws a control of its own.** Every recovery these six
 * name — `Show weak proposals`, the other tabs — is already on screen above
 * the list, drawn by `Proposals.tsx`, so this names it in words rather than
 * offering a second button that does the same thing from a different place.
 * The library states that a scan fixes name the screen that does it,
 * Configuration → Libraries, and the shell command beside it, and `no-grant`
 * names Configuration → Users, for the same reason: none of those acts is on
 * the page that shows them.
 */
export type EmptyKind =
  | 'no-libraries'
  | 'no-grant'
  | 'no-library'
  | 'no-group'
  | 'not-scanned'
  | 'scanning'
  | 'no-matches'
  | 'no-works'
  | 'inbox-clear'
  | 'inbox-weak-hidden'
  | 'kind-answered'
  | 'decided-none'
  | 'decided-weak-hidden'
  | 'decided-kind-none'
  | 'align-clear'
  | 'align-decided-none'

export interface EmptyStateProps {
  kind: EmptyKind
  /** What was searched, for `no-matches`. */
  query?: string
  /**
   * Which kind's tab is selected, as `kindLabel` writes it, for
   * `kind-answered` and `decided-kind-none`.
   */
  label?: string
  /**
   * Which decided state the inbox is showing, for the three `decided-*` kinds
   * and `align-decided-none`.
   */
  decided?: 'accepted' | 'dismissed'
  /** The scan's step, for `scanning`: with its count for an administrator. */
  step?: string
  /** A scan holds the library, for `no-matches`. */
  scanning?: boolean
}

export function EmptyState({
  kind,
  query,
  label,
  decided,
  step,
  scanning = false,
}: EmptyStateProps) {
  if (kind === 'no-libraries') {
    return (
      <section className="empty">
        <h2>No library yet</h2>
        <p>
          Nothing has been added to this server. An administrator makes a
          library from directories of archives on Configuration → Libraries, or
          from the shell:
        </p>
        <pre>taiyaku library scan --add /path/to/manga --library Manga</pre>
        <p>
          A scan reads what is on disk — series, volumes, editions and page
          counts — without writing anything back into the tree.
        </p>
      </section>
    )
  }
  if (kind === 'no-grant') {
    return (
      <section className="empty">
        <h2>No library shared</h2>
        <p>
          No library has been shared with this account. An administrator can
          grant one in Configuration → Users.
        </p>
      </section>
    )
  }
  if (kind === 'not-scanned') {
    return (
      <section className="empty">
        <h2>Not read yet</h2>
        <p>
          This library has directories, and nothing has scanned them. Scan
          library, on Configuration → Libraries, reads them, and so does:
        </p>
        <pre>taiyaku library scan</pre>
      </section>
    )
  }
  // A read library whose grid is empty with no chip or search set (O520): "No
  // series match this filter." would send someone looking for a filter that
  // is not set. The status counts no files, so the line cannot say why the
  // scans found nothing, only that they did.
  if (kind === 'no-works') {
    return (
      <section className="empty">
        <h2>Nothing to read yet</h2>
        <p>The scans so far found no series or volume to read.</p>
      </section>
    )
  }
  // A library a scan holds (O311): a first scan's works come only after its
  // hashing, so "Not read yet", or "Nothing to read yet" once a directory's
  // walk is saved, would stand for it until then.
  if (kind === 'scanning') {
    return (
      <section className="empty">
        <h2>Scanning</h2>
        <p>{step}</p>
      </section>
    )
  }
  if (kind === 'no-library') {
    return (
      <section className="empty">
        <h2>No such library</h2>
        <p>
          There is no library here to show: it may have been removed, or this
          account may not see it.
        </p>
      </section>
    )
  }
  // A group the sidebar draws none for, as `no-library` is a library the
  // status does not list: nothing to scan, and nothing this account can do.
  if (kind === 'no-group') {
    return (
      <section className="empty">
        <h2>No such group</h2>
        <p>
          There is no group here to show: it may have been deleted, or this
          account may not see any of its libraries.
        </p>
      </section>
    )
  }
  if (kind === 'inbox-clear') {
    return (
      <section className="empty">
        <h2>Nothing to answer</h2>
        <p>No proposal is waiting on a decision. A scan raises new ones:</p>
        <pre>taiyaku library scan</pre>
      </section>
    )
  }
  // Align suggestions can be waiting beside this: All counts them without
  // listing them, and no threshold hides one, so the words are of proposals.
  if (kind === 'inbox-weak-hidden') {
    return (
      <section className="empty">
        <h2>No proposals to show</h2>
        <p>
          No proposal is open above the score threshold. Show weak proposals
          reveals the ones below it — a weak proposal is hidden, never dropped.
        </p>
      </section>
    )
  }
  if (kind === 'kind-answered') {
    return (
      <section className="empty">
        <h2>Nothing here</h2>
        <p>
          {label === undefined || label === ''
            ? 'No proposal of this kind is waiting on a decision.'
            : `No ${label} proposal is waiting on a decision.`}{' '}
          The other tabs hold what is.
        </p>
      </section>
    )
  }
  if (kind === 'decided-none') {
    return (
      <section className="empty">
        <h2>Nothing {decided}</h2>
        <p>No proposal in this library has been {decided}.</p>
      </section>
    )
  }
  if (kind === 'decided-weak-hidden') {
    return (
      <section className="empty">
        <h2>No {decided} proposals to show</h2>
        <p>
          No {decided} proposal is above the score threshold. Show weak
          proposals reveals the ones below it.
        </p>
      </section>
    )
  }
  if (kind === 'decided-kind-none') {
    return (
      <section className="empty">
        <h2>Nothing here</h2>
        <p>
          {label === undefined || label === ''
            ? `No proposal of this kind has been ${decided}.`
            : `No ${label} proposal has been ${decided}.`}{' '}
          The other tabs hold what has.
        </p>
      </section>
    )
  }
  // The Align tab's two. Its rows are pairs of volumes, under no threshold, so
  // an empty list there hides nothing a control could bring back.
  if (kind === 'align-clear') {
    return (
      <section className="empty">
        <h2>Nothing to align</h2>
        <p>
          No pair of volumes is waiting on a decision. A scan compares the pages
          of new volumes, joins the ones that match closely, and lists the ones
          that match in part here.
        </p>
      </section>
    )
  }
  if (kind === 'align-decided-none') {
    return (
      <section className="empty">
        <h2>Nothing {decided}</h2>
        <p>No pair of volumes is {decided}.</p>
      </section>
    )
  }
  return (
    <section className="empty">
      <h2>Nothing here</h2>
      <p>
        {query === undefined || query === ''
          ? 'No series match this filter.'
          : `Nothing matched ${query}.`}
      </p>
      {scanning && <p>A scan is still running.</p>}
    </section>
  )
}
