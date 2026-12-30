import type { BlobKind, Item } from './item.ts'
import { connect } from './rpc.ts'
import { pixels } from './pixels.ts'
import { LARGEST_ORIGINAL_PIXELS, isPicture, largestPicture, sniff } from './sniff.ts'
import type { Vault } from './vault.worker.ts'

export const vault = connect<Vault>(
  new Worker(new URL('./vault.worker.ts', import.meta.url), { type: 'module' }),
)

const asBlob = (bytes: Uint8Array, type: string) =>
  new Blob([bytes as Uint8Array<ArrayBuffer>], { type })

/** A picture that is safe to show, or null if it is something else. */
export async function loadPicture(
  item: Item,
  kind: 'thumbnail' | 'preview',
  signal?: AbortSignal,
): Promise<Blob | null> {
  const bytes = await vault.picture([item.id, kind], { signal })
  const type = bytes && sniff(bytes)
  if (!bytes || !isPicture(type) || pixels(bytes, type) > largestPicture(kind).pixels) return null
  return asBlob(bytes, type)
}

const STEP = 2 << 20
const PARALLEL = 3

/** Reads a file from front to back, a few steps ahead. */
export async function* readAll(
  item: Item,
  kind: BlobKind,
  signal?: AbortSignal,
  start = 0,
  end?: number,
): AsyncGenerator<Uint8Array> {
  const last = end ?? (await vault.size([item.id, kind], { signal }))
  const ahead: Promise<Uint8Array>[] = []
  let position = start
  while (position < last || ahead.length > 0) {
    while (position < last && ahead.length < PARALLEL) {
      const to = Math.min(position + STEP, last)
      const part = vault.read([item.id, kind, position, to], { signal })
      // Reported when it is its turn.
      part.catch(() => {})
      ahead.push(part)
      position = to
    }
    const part = await ahead.shift()
    if (part) yield part
  }
}

/** Everything in one blob, for small files. */
export async function loadBlob(
  item: Item,
  kind: BlobKind,
  type: string,
  signal?: AbortSignal,
  progress?: (bytes: number) => void,
): Promise<Blob> {
  const parts: Uint8Array<ArrayBuffer>[] = []
  for await (const part of readAll(item, kind, signal)) {
    parts.push(part as Uint8Array<ArrayBuffer>)
    progress?.(part.length)
  }
  return new Blob(parts, { type })
}

/** The original for looking at it, or null if it would need too much memory. */
export async function loadOriginal(item: Item, signal?: AbortSignal): Promise<Blob | null> {
  const blob = await loadBlob(item, 'original', item.mime, signal)
  const head = new Uint8Array(await blob.slice(0, 1 << 20).arrayBuffer())
  return pixels(head, sniff(head) ?? '') > LARGEST_ORIGINAL_PIXELS ? null : blob
}
