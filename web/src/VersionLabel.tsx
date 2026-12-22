/**
 * The build's label at the sidebar's foot, above More: the short commit, or
 * "unknown build" when the build carries none. It is a link to About, and
 * the way there for every account, so it is drawn with or without a commit.
 *
 * **A `*` after the commit marks a build whose tracked files differed from
 * it**, which `/api/about` answers as `dirty`. The link's
 * name says so in words, which a star read aloud does not.
 *
 * **A try server's name goes before the commit**, in the text and in the
 * link's name (`tryLabel.ts`): the commit alone does not tell a reader which
 * branch the screen came from.
 *
 * **Nothing is drawn until `/api/about` answers, and nothing if it fails**
 * before any answer is kept, the open count's rule in `Shell.tsx` for the
 * same reason: the label is an ornament on every screen, and About itself is
 * where a failure is shown. The line it takes is held either way
 * (`shell.css`), so the foot does not move under the pointer when the answer
 * lands, unless a try server's long name wraps the label. The answer is the
 * read store's `ABOUT`, which About and `/account` draw too, so a page drawn
 * with the label shares its request, and a later visit's read of it moves the
 * label too.
 *
 * **Current on `/about` and the pages beneath it**, which `NavLink` marks
 * with `aria-current` on its own. More is not marked there: About is not
 * behind it, and `AccountMenu.tsx`'s `INSIDE` does not list it.
 */
import { NavLink } from 'react-router'
import { type About, shortCommit } from './about'
import { ABOUT } from './pageReads'
import { tryLabel } from './tryLabel'
import { usePage } from './usePage'

export function VersionLabel() {
  const {
    answers: [answer],
  } = usePage<[About]>([ABOUT])

  const label = answer === undefined ? undefined : labelOf(answer)
  return (
    <p className="version-label">
      {label !== undefined && (
        <NavLink to="/about" aria-label={label.name}>
          {label.text}
        </NavLink>
      )}
    </p>
  )
}

/** What the link reads, and the name it is announced by. */
function labelOf(answer: About): { text: string; name: string } {
  const server = tryLabel()
  const before = server === '' ? '' : `${server} · `
  const about = server === '' ? 'About' : `About, ${server}`
  if (answer.commit === null) {
    return { text: `${before}unknown build`, name: `${about}, unknown build` }
  }
  const short = shortCommit(answer.commit)
  return answer.dirty
    ? {
        text: `${before}${short}*`,
        name: `${about}, build ${short}, with uncommitted changes`,
      }
    : { text: `${before}${short}`, name: `${about}, build ${short}` }
}
