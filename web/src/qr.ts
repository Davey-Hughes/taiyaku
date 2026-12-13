import { encode } from 'uqr'

/** Compact SVG path representation of a QR code matrix in module units. */
export interface QrMatrixSvg {
  size: number
  path: string
}

/** Build a `taiyaku://connect` deep-link URI from a server origin and secret. */
export function connectUri(origin: string, secret: string): string {
  const normalized = origin.replace(/\/+$/, '')
  return `taiyaku://connect?url=${encodeURIComponent(normalized)}&key=${encodeURIComponent(secret)}`
}

/**
 * Encode `text` into a QR matrix with medium error correction and a 4-module
 * quiet zone, returning the total module dimension and a single SVG path.
 */
export function qrSvg(text: string): QrMatrixSvg {
  const matrix = encode(text, { ecc: 'M', border: 4 })
  const parts: string[] = []
  for (let row = 0; row < matrix.size; row++) {
    for (let col = 0; col < matrix.size; col++) {
      if (matrix.data[row][col]) {
        parts.push(`M${col},${row}h1v1h-1z`)
      }
    }
  }
  return { size: matrix.size, path: parts.join('') }
}
