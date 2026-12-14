import { readFileSync } from 'node:fs'
import { join } from 'node:path'
import { Resvg } from '@resvg/resvg-js'
import type { Plugin } from 'vite'

const ICO_FILE = 'favicon.ico'
const ICO_SIZES = [16, 32, 48] as const

/** Rasterize each frame at its native size so the smallest keeps its detail. */
export function faviconIco(svg: string): Buffer {
  const frames = ICO_SIZES.map((size) => ({
    size,
    data: new Resvg(svg, { fitTo: { mode: 'width', value: size } }).render().asPng(),
  }))

  // An ICO has a six-byte header and a 16-byte directory entry per frame.
  const header = Buffer.alloc(6)
  header.writeUInt16LE(1, 2)
  header.writeUInt16LE(frames.length, 4)

  let offset = header.length + 16 * frames.length
  const entries = frames.map(({ size, data }) => {
    const entry = Buffer.alloc(16)
    entry.writeUInt8(size, 0)
    entry.writeUInt8(size, 1)
    entry.writeUInt16LE(1, 4)
    entry.writeUInt16LE(32, 6)
    entry.writeUInt32LE(data.length, 8)
    entry.writeUInt32LE(offset, 12)
    offset += data.length
    return entry
  })
  return Buffer.concat([header, ...entries, ...frames.map(({ data }) => data)])
}

export function favicons(): Plugin {
  let source: string
  // Read on demand so a change to the SVG shows on the next request in dev.
  const icon = () => faviconIco(readFileSync(source, 'utf8'))

  return {
    name: 'taiyaku-favicons',
    configResolved(config) {
      source = join(config.publicDir, 'favicon.svg')
    },
    configureServer(server) {
      server.middlewares.use((req, res, next) => {
        if (req.url?.split('?')[0] !== `/${ICO_FILE}`) return next()
        if (req.method !== 'GET' && req.method !== 'HEAD') return next()
        res.setHeader('Content-Type', 'image/x-icon')
        res.end(icon())
      })
    },
    generateBundle() {
      this.emitFile({ type: 'asset', fileName: ICO_FILE, source: icon() })
    },
  }
}
