import { act } from 'react'
import { expect, it } from 'vitest'

// Apart from `act.test.tsx`: `mount`, imported there, unmounts inside an `act`
// after each test, which lets go of the queue a thrown one leaves.
it('does not take an act that ended by throwing for one still open', async () => {
  await expect(
    act(async () => {
      throw new Error('refused')
    }),
  ).rejects.toThrow('refused')
})
