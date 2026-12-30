/** Reads parts of a video for a player that jumps around and asks for small pieces. */

import { sleep } from './api.ts'

/** Every file is encrypted in parts of this size or smaller. */
const BLOCK = 256 << 10
const AHEAD = 4
/** 8 MB, so that a few pieces side by side do not load the same again. */
const KEPT = 32
const NEARBY = 16
const QUIET = 500

export type ReadBlock = (start: number, end: number, signal: AbortSignal) => Promise<Uint8Array>

interface Block {
  content: Promise<Uint8Array>
  controller: AbortController
  readers: number
  isLoaded: boolean
}

export class Blocks {
  readonly #size: number
  readonly #read: ReadBlock
  readonly #blocks = new Map<number, Block>()
  /** The last small piece that was asked for. */
  #small = { index: 0, open: 0, time: -QUIET }

  constructor(size: number, read: ReadBlock) {
    this.#size = size
    this.#read = read
  }

  #take(index: number): Block {
    let block = this.#blocks.get(index)
    if (!block) {
      const controller = new AbortController()
      const start = index * BLOCK
      const content = this.#read(start, Math.min(start + BLOCK, this.#size), controller.signal)
      const added: Block = { content, controller, readers: 0, isLoaded: false }
      block = added
      // Reported when it is its turn.
      content.then(
        () => (added.isLoaded = true),
        () => {
          if (this.#blocks.get(index) === added) this.#blocks.delete(index)
        },
      )
    }
    // The last one in the map is the one used last.
    this.#blocks.delete(index)
    this.#blocks.set(index, block)
    block.readers++
    return block
  }

  #leave(index: number, block: Block): void {
    block.readers--
    if (block.readers === 0 && !block.isLoaded) {
      block.controller.abort()
      if (this.#blocks.get(index) === block) this.#blocks.delete(index)
    }
    for (const [other, { readers }] of this.#blocks) {
      if (this.#blocks.size <= KEPT) break
      if (readers === 0) this.#blocks.delete(other)
    }
  }

  /** After a jump WebKit asks for small pieces there, and next to that fills the gap before
   * it with a long read. That one has to wait, or the picture takes many seconds. */
  #isInTheWay(index: number): boolean {
    const { index: small, open, time } = this.#small
    return small - index > NEARBY && (open > 0 || performance.now() - time < QUIET)
  }

  /** Browsers may tell only later that a player is gone. */
  stop(): void {
    for (const { controller } of this.#blocks.values()) controller.abort()
    this.#blocks.clear()
  }

  /** What nobody waits for any more is stopped as soon as `signal` fires. */
  async *read(start: number, end: number, signal: AbortSignal): AsyncGenerator<Uint8Array> {
    const last = Math.ceil(end / BLOCK)
    const taken = new Map<number, Block>()
    const leaveAll = () => {
      for (const [index, block] of taken) this.#leave(index, block)
      taken.clear()
    }
    signal.addEventListener('abort', leaveAll, { once: true })
    // The end of the file is short too, but there the player only looks for the index.
    const isSmall = end - start <= BLOCK && end < this.#size
    if (isSmall) {
      this.#small.index = Math.floor(start / BLOCK)
      this.#small.open++
    }
    try {
      // The first block gets the whole connection, that is what the player waits for.
      let ahead = 1
      for (let index = Math.floor(start / BLOCK); index < last; index++) {
        while (!isSmall && this.#isInTheWay(index)) await sleep(100, signal)
        signal.throwIfAborted()
        for (let next = index; next < Math.min(index + ahead, last); next++) {
          if (!taken.has(next)) taken.set(next, this.#take(next))
        }
        const block = taken.get(index)
        if (!block) return
        const content = await block.content
        const from = index * BLOCK
        // A copy, because the receiver takes it away.
        const part = content.slice(Math.max(0, start - from), end - from)
        if (taken.delete(index)) this.#leave(index, block)
        ahead = Math.min(ahead + 1, AHEAD)
        yield part
      }
    } finally {
      if (isSmall) {
        this.#small.open--
        this.#small.time = performance.now()
      }
      signal.removeEventListener('abort', leaveAll)
      leaveAll()
    }
  }
}
