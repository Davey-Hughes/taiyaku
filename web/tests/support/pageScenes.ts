import type { Gray } from '../../src/pageMatch/matcher'

/** A shape in units of its art's height, from the art's top-left. */
export type Shape =
  | { rect: [number, number, number, number]; ink: number }
  | { disc: [number, number, number]; ink: number }

export interface Scene {
  width: number
  shapes: Shape[]
}

export interface ScenePage {
  width: number
  height: number
  scene?: string
  art?: [left: number, top: number, height: number]
}

function holds(shape: Shape, u: number, v: number): boolean {
  if ('rect' in shape) {
    const [x0, y0, x1, y1] = shape.rect
    return u >= x0 && u < x1 && v >= y0 && v < y1
  }
  const [cx, cy, radius] = shape.disc
  return (u - cx) ** 2 + (v - cy) ** 2 <= radius ** 2
}

/**
 * The page the contract describes: grey 255, then at each pixel centre the ink
 * of the last shape holding it. Generated, so no published page is needed; the
 * iOS tests keep their own copy of these few lines.
 */
export function sceneGray(
  page: ScenePage,
  scenes: Record<string, Scene>,
): Gray {
  const data = new Float32Array(page.width * page.height).fill(255)
  if (page.scene !== undefined && page.art !== undefined) {
    const scene = scenes[page.scene]
    const [left, top, height] = page.art
    for (let y = 0; y < page.height; y++) {
      for (let x = 0; x < page.width; x++) {
        const u = (x + 0.5 - left) / height
        const v = (y + 0.5 - top) / height
        for (const shape of scene.shapes)
          if (holds(shape, u, v)) data[y * page.width + x] = shape.ink
      }
    }
  }
  return { width: page.width, height: page.height, data }
}
