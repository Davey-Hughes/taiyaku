import { expect, it, onTestFinished } from 'vitest'
import { page } from 'vitest/browser'
import { dragged, frames } from './motion'

it('a size a drag gave the frame gives way to a later page.viewport, whether or not the size is Vitest’s last', async () => {
  const was = [innerWidth, innerHeight] as const
  onTestFinished(() => page.viewport(...was))
  const sizes: string[] = []
  const read = async (step: string) => {
    await frames(2)
    sizes.push(`${step}: ${innerWidth} × ${innerHeight}`)
  }
  await page.viewport(1000, 700)
  await dragged([{ width: 900 }])
  await read('dragged to 900 wide')
  // The size Vitest set last, so it sends nothing to the browser.
  await page.viewport(1000, 700)
  await read('page.viewport at its last size')
  await dragged([{ height: 500 }])
  await read('dragged to 500 high')
  await page.viewport(1100, 700)
  await read('page.viewport at a new size')
  expect(sizes).toEqual([
    'dragged to 900 wide: 900 × 700',
    'page.viewport at its last size: 1000 × 700',
    'dragged to 500 high: 1000 × 500',
    'page.viewport at a new size: 1100 × 700',
  ])
})
