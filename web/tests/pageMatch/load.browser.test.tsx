import { describe, expect, it } from 'vitest'
import { measureInWorker } from '../../src/pageMatch/load'
import { scenePng } from '../support/servedScenes'

const address = async (page: Parameters<typeof scenePng>[0]) =>
  `data:image/png;base64,${await scenePng(page)}`

describe('measureInWorker', () => {
  it('recovers the scale of two generated pages', async () => {
    const a = await address({
      width: 680,
      height: 960,
      scene: 'panels',
      art: [46.24, 48, 864],
    })
    const b = await address({
      width: 640,
      height: 960,
      scene: 'panels',
      art: [41.2, 88, 820],
    })
    const m = await measureInWorker(a, b)
    expect(m.kind).toBe('matched')
    if (m.kind !== 'matched') return
    const s = 864 / 820
    expect(Math.abs(m.s - s)).toBeLessThan(0.004)
    expect(Math.abs(m.dx)).toBeLessThan(0.003)
    expect(Math.abs(m.dy - (s * 18) / 960)).toBeLessThan(0.003)
  })
})
