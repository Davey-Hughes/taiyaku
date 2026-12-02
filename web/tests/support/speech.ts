import { onTestFinished, vi } from 'vitest'

/**
 * A speech engine that speaks nothing, with an English voice, for this test:
 * the utterances asked of it, which it hands back, each started and ended
 * when the test says. The real engine is put back when the test ends.
 */
export function speaksNothing(): SpeechSynthesisUtterance[] {
  const real = {
    synthesis: globalThis.speechSynthesis,
    utterance: globalThis.SpeechSynthesisUtterance,
  }
  const spoken: SpeechSynthesisUtterance[] = []
  vi.stubGlobal('speechSynthesis', {
    getVoices: () => [{ lang: 'en-GB', name: 'Daniel' }],
    speak: (u: SpeechSynthesisUtterance) => spoken.push(u),
    cancel: () => {},
  })
  vi.stubGlobal(
    'SpeechSynthesisUtterance',
    class {
      lang = ''
      rate = 1
      voice: unknown = null
      onstart?: (event: Event) => void
      onend?: (event: Event) => void
      onerror?: (event: Event) => void
      readonly text: string
      constructor(text: string) {
        this.text = text
      }
    },
  )
  onTestFinished(() => {
    vi.stubGlobal('speechSynthesis', real.synthesis)
    vi.stubGlobal('SpeechSynthesisUtterance', real.utterance)
  })
  return spoken
}
