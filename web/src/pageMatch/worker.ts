import {
  GRAY_HEIGHT,
  type Gray,
  type Measurement,
  measurePair,
  toGray,
} from './matcher'

export interface WorkerJob {
  id: number
  a: ImageBitmap
  b: ImageBitmap
}

export type WorkerReply =
  | { id: number; measurement: Measurement }
  | { id: number; error: string }

// The app's `lib` is DOM, whose `self` is a Window.
const scope = self as unknown as {
  onmessage: ((event: MessageEvent<WorkerJob>) => void) | null
  postMessage(reply: WorkerReply): void
}

function grayOf(bitmap: ImageBitmap): Gray {
  const height = GRAY_HEIGHT
  const width = Math.max(1, Math.round((bitmap.width / bitmap.height) * height))
  const canvas = new OffscreenCanvas(width, height)
  const context = canvas.getContext('2d', { willReadFrequently: true })
  if (!context) throw new Error('No 2d context')
  context.imageSmoothingQuality = 'high'
  context.drawImage(bitmap, 0, 0, width, height)
  return toGray(context.getImageData(0, 0, width, height).data, width, height)
}

scope.onmessage = ({ data }) => {
  try {
    const a = grayOf(data.a)
    const b = grayOf(data.b)
    scope.postMessage({ id: data.id, measurement: measurePair(a, b) })
  } catch (error) {
    scope.postMessage({
      id: data.id,
      error: error instanceof Error ? error.message : String(error),
    })
  } finally {
    // Both, whichever step failed: a bitmap is held until closed or
    // collected, and closing one twice does nothing.
    data.a.close()
    data.b.close()
  }
}
