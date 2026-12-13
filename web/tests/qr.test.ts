import { describe, expect, it } from 'vitest'
import { connectUri, qrSvg } from '../src/qr'

describe('connectUri', () => {
  it('builds a taiyaku connect URI and strips trailing slashes from origin', () => {
    expect(connectUri('https://taiyaku.example.com/', 'tyk_abc123')).toBe(
      'taiyaku://connect?url=https%3A%2F%2Ftaiyaku.example.com&key=tyk_abc123',
    )
    expect(connectUri('https://taiyaku.example.com///', 'tyk_abc123')).toBe(
      'taiyaku://connect?url=https%3A%2F%2Ftaiyaku.example.com&key=tyk_abc123',
    )
  })

  it('preserves port and encodes url and key query params', () => {
    expect(connectUri('http://100.64.0.1:8484', 'tyk_xyz')).toBe(
      'taiyaku://connect?url=http%3A%2F%2F100.64.0.1%3A8484&key=tyk_xyz',
    )
  })
})

describe('qrSvg', () => {
  it('emits a compact SVG path with a 4-module quiet zone', () => {
    const uri = connectUri('https://taiyaku.example.com', 'tyk_abc123')
    const { size, path } = qrSvg(uri)

    expect(size).toBeGreaterThanOrEqual(29)
    expect(path.length).toBeGreaterThan(0)
    expect(path).toContain('M')
    expect(path).toContain('h1v1h-1z')

    const coords = [...path.matchAll(/M(\d+),(\d+)h1v1h-1z/g)]
    expect(coords.length).toBeGreaterThan(0)
    for (const [, xStr, yStr] of coords) {
      const x = Number(xStr)
      const y = Number(yStr)
      expect(x).toBeGreaterThanOrEqual(4)
      expect(x).toBeLessThanOrEqual(size - 5)
      expect(y).toBeGreaterThanOrEqual(4)
      expect(y).toBeLessThanOrEqual(size - 5)
    }
    expect(coords.map((m) => m[0]).join('')).toBe(path)
  })
})
