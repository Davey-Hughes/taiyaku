import { act } from 'react'

/**
 * Waits until the page's fonts have landed and the text has been laid out
 * again for them. The book's own face lands whenever its file comes, and the
 * reader then places itself again: a draw no input asked for, and until it a
 * page cut by the fallback face. Frames come first, since the text asks for
 * its face only as it is laid out.
 */
export async function fontsLanded() {
  const settled = async () => {
    for (let i = 0; i < 3; i++) {
      await act(() => new Promise((done) => requestAnimationFrame(done)))
    }
  }
  await settled()
  do {
    await act(() => document.fonts.ready)
    await settled()
  } while (document.fonts.status !== 'loaded')
}
