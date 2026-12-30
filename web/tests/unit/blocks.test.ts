import { describe, expect, it, vi } from 'vitest'

import { Blocks } from '../../src/lib/blocks.ts'

const KIB = 1024
const SIZE = 10_000 * KIB
const byteAt = (position: number) => (position * 7 + (position >> 8)) % 256

/** Answers only when told to, and remembers what was asked for. */
function source() {
  const asked: { start: number; signal: AbortSignal; answer: () => void }[] = []
  const blocks = new Blocks(
    SIZE,
    (start, end, signal) =>
      new Promise((resolve, reject) => {
        signal.addEventListener('abort', () => reject(new Error('aborted')))
        const answer = () =>
          resolve(Uint8Array.from({ length: end - start }, (_, i) => byteAt(start + i)))
        asked.push({ start, signal, answer })
        if (isFast) answer()
      }),
  )
  let isFast = true
  return { blocks, asked, slow: () => (isFast = false) }
}

async function collect(parts: AsyncIterable<Uint8Array>): Promise<number[]> {
  const all: number[] = []
  for await (const part of parts) for (const byte of part) all.push(byte)
  return all
}
const settled = () => new Promise((resolve) => setTimeout(resolve))

describe('blocks', () => {
  it.each([
    [0, 2],
    [100, 300 * KIB],
    [256 * KIB, 512 * KIB],
    [SIZE - 5, SIZE],
  ])('gives exactly the bytes from %i to %i', async (start, end) => {
    const { blocks } = source()
    const expected = Array.from({ length: end - start }, (_, i) => byteAt(start + i))
    expect(await collect(blocks.read(start, end, new AbortController().signal))).toEqual(expected)
  })

  it('loads a block once, even if the receiver takes the bytes away', async () => {
    const { blocks, asked } = source()
    const { signal } = new AbortController()
    for await (const part of blocks.read(0, 100, signal)) structuredClone(part, { transfer: [part.buffer] })
    expect(await collect(blocks.read(50, 52, signal))).toEqual([byteAt(50), byteAt(51)])
    expect(asked).toHaveLength(1)
  })

  it('asks for the first block alone and never far ahead', async () => {
    const { blocks, asked, slow } = source()
    slow()
    const parts = blocks.read(0, SIZE, new AbortController().signal)
    for (const [taken, open] of [1, 3, 5, 7, 8].entries()) {
      const next = parts.next()
      await settled()
      expect(asked).toHaveLength(open)
      asked[taken]?.answer()
      await next
    }
  })

  it('stops what nobody needs after a jump, and keeps what another one waits for', async () => {
    const { blocks, asked, slow } = source()
    slow()
    const old = new AbortController()
    const first = blocks.read(0, 100, old.signal).next()
    const shared = blocks.read(50, 60, new AbortController().signal).next()
    const elsewhere = blocks.read(1024 * KIB, 1025 * KIB, old.signal).next()
    await settled()
    old.abort()
    await expect(elsewhere).rejects.toThrow('aborted')
    expect(asked.map(({ signal }) => signal.aborted)).toEqual([false, true])
    asked[0]?.answer()
    expect((await shared).value).toHaveLength(10)
    await first
    // Stopped ones are loaded again.
    void blocks.read(1024 * KIB, 1025 * KIB, new AbortController().signal).next()
    await settled()
    expect(asked).toHaveLength(3)
  })

  it('lets a long read before them wait for small pieces', async () => {
    vi.useFakeTimers()
    const { blocks, asked, slow } = source()
    slow()
    const { signal } = new AbortController()
    const small = collect(blocks.read(5120 * KIB, 5184 * KIB, signal))
    const long = blocks.read(0, SIZE, signal).next()
    void blocks.read(9984 * KIB, SIZE, signal).next()
    await vi.advanceTimersByTimeAsync(5000)
    expect(asked.map(({ start }) => start / KIB)).toEqual([5120, 9984])
    asked[0]?.answer()
    await small
    await vi.advanceTimersByTimeAsync(300)
    expect(asked).toHaveLength(2)
    await vi.advanceTimersByTimeAsync(300)
    expect(asked).toHaveLength(3)
    vi.useRealTimers()
    asked[2]?.answer()
    expect((await long).value).toHaveLength(256 * KIB)
  })

  it('forgets the oldest', async () => {
    const { blocks, asked } = source()
    const { signal } = new AbortController()
    for await (const _ of blocks.read(0, SIZE, signal));
    expect(asked).toHaveLength(40)
    await collect(blocks.read(SIZE - 10, SIZE, signal))
    expect(asked).toHaveLength(40)
    await collect(blocks.read(0, 10, signal))
    expect(asked).toHaveLength(41)
  })
})
