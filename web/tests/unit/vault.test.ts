import { expect, test, vi } from 'vitest'

import type { Item } from '../../src/lib/item.ts'
import { largestPicture } from '../../src/lib/sniff.ts'

const picture = vi.hoisted(() => vi.fn<() => Promise<Uint8Array | null>>())
vi.mock('../../src/lib/rpc.ts', () => ({ connect: () => ({ picture }) }))
vi.stubGlobal('Worker', vi.fn(function () {}))
const { loadPicture } = await import('../../src/lib/vault.ts')

function png(width: number, height: number): Uint8Array {
  const file = Uint8Array.from('\x89PNG\r\n\x1A\n'.padEnd(24, '\0'), (l) => l.charCodeAt(0))
  new DataView(file.buffer).setUint32(16, width)
  new DataView(file.buffer).setUint32(20, height)
  return file
}

test('previews that are far too large are not shown', async () => {
  const load = () => loadPicture({ id: 'a' } as Item, 'preview')
  picture.mockResolvedValue(png(2000, 1500))
  expect((await load())?.type).toBe('image/png')
  picture.mockResolvedValue(png(30_000, 30_000))
  expect(await load()).toBeNull()
  // The worker has refused to load it.
  picture.mockResolvedValue(null)
  expect(await load()).toBeNull()
  expect(largestPicture('preview').bytes).toBeLessThan(50e6)
})
