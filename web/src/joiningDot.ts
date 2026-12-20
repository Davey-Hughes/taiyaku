/**
 * A dot written between two parts of one line of text (" · this is you", a
 * last scan's time and outcome), held to the words either side of it by
 * no-break spaces, so that a line wrapping there neither starts nor ends
 * with it. The dots the stylesheet draws between items are marked by
 * `lineEnds.ts`'s `useLineEnds` instead.
 */
export const JOINING_DOT = '\u00a0·\u00a0'

/**
 * A dot that ends one part of a line that may wrap after it (a scan's step
 * and its figures, a time and its outcome), held to the part's last word by
 * a no-break space, so that no line starts with it. `lineEnds.ts`'s
 * `useLineEnds` marks a part that ends a line, and the stylesheet hides its
 * dot there, so that no line ends with one either.
 */
export const ENDING_DOT = '\u00a0·'
