/**
 * Where the walk starts, out from the block's edge: Chromium and WebKit read
 * a point under a pixel out from it as the block itself, which would end the
 * walk before it reached the number. A number's digits end further out than
 * this at any text size a reader sets.
 */
const FROM = 1.5

/**
 * Where `block`'s printed number (`[data-line]::before`) is drawn, read off
 * the screen, as a pseudo-element has no box and an unpositioned one no
 * offsets. Walking out from the block's inline-start edge along `line`, its
 * text's first box, `near` is where a point first hits the block, the
 * number's end; `width` is the digits' advance in the number's font, as the
 * rest of its box is indent, which draws nothing. Throws where the walk starts
 * outside `.book-text` (a bar over the line) or no point is the block.
 */
export function numberBox(block: HTMLElement): {
  near: number
  width: number
  line: DOMRect
} {
  const range = document.createRange()
  range.selectNodeContents(block.querySelector('[data-text]') ?? block)
  const line = [...range.getClientRects()].find(
    (rect) => rect.width > 0 && rect.height > 0,
  )
  if (line === undefined) throw new Error('the block draws no text')
  const vertical = getComputedStyle(block).writingMode.startsWith('vertical')
  // A note's dot sits beside the first line too, over the number's near end,
  // and WebKit lists no pseudo-element's block under it (`elementsFromPoint`),
  // so the dot is hidden while the walk reads past it.
  const dots = [...block.querySelectorAll<HTMLElement>('.book-note-mark')]
  for (const dot of dots) dot.style.visibility = 'hidden'
  const edge = block.getBoundingClientRect()
  const out = (distance: number) =>
    vertical
      ? document.elementFromPoint(
          line.left + line.width / 2,
          edge.top - distance,
        )
      : document.elementFromPoint(
          edge.left - distance,
          line.top + line.height / 2,
        )
  const first = out(FROM)
  const text = first?.closest<HTMLElement>('.book-text')
  if (text == null) {
    for (const dot of dots) dot.style.removeProperty('visibility')
    throw new Error(
      `beside block ${block.dataset.block ?? block.dataset.pick}, ${first?.outerHTML.slice(0, 80) ?? 'nothing'} is over the line`,
    )
  }
  const reach = 6 * Number.parseFloat(getComputedStyle(block).fontSize)
  let near: number | undefined
  for (let distance = FROM; distance <= reach; distance += 0.5) {
    if (out(distance) === block) {
      near = distance
      break
    }
  }
  for (const dot of dots) dot.style.removeProperty('visibility')
  if (near === undefined) {
    throw new Error(
      `no number drawn beside block ${block.dataset.block ?? block.dataset.pick}`,
    )
  }
  const number = getComputedStyle(block, '::before')
  const probe = document.createElement('span')
  probe.textContent = block.dataset.line ?? ''
  Object.assign(probe.style, {
    position: 'absolute',
    visibility: 'hidden',
    whiteSpace: 'nowrap',
    textIndent: '0',
    fontFamily: number.fontFamily,
    fontSize: number.fontSize,
    fontWeight: number.fontWeight,
    fontStyle: number.fontStyle,
  })
  // WebKit drops a vertical text's scroll position as anything is laid out
  // in it, which would move every block from where it was read.
  const { scrollLeft, scrollTop } = text
  block.after(probe)
  const set = probe.getBoundingClientRect()
  probe.remove()
  text.scrollLeft = scrollLeft
  text.scrollTop = scrollTop
  return { near, width: vertical ? set.height : set.width, line }
}
