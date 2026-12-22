/**
 * How far a part-read work is read, as a line at the foot of its cover
 * (O132), drawn by `library.css`'s `.read-line` inside the cover box so that
 * every line in a row lies at one height. `percent` is the place's share,
 * the one the reader shows, carried as `data-read` with a rule per share:
 * the server's content security policy drops a style attribute from the
 * first page. A grid's line is `spoken`, an image saying "N% read"; a
 * Continue card's is hidden, since its caption says the same.
 */
export function ReadLine({
  percent,
  spoken,
}: {
  percent: number
  spoken: boolean
}) {
  return (
    <span
      className="read-line"
      data-read={percent}
      {...(spoken
        ? { role: 'img', 'aria-label': `${percent}% read` }
        : { 'aria-hidden': true })}
    />
  )
}
