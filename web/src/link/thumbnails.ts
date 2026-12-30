import type { Item } from '../lib/item.ts'
import { loadPicture } from '../lib/vault.ts'

const PARALLEL = 8
/** Decrypted thumbnails that stay in memory, about 20 KB each. */
const KEPT = 1500

interface Wanted {
  item: Item
  controller: AbortController
  promise: Promise<Blob | null>
  start: () => void
}

const kept = new Map<string, Blob | null>()
const wanted = new Map<string, Wanted>()
const queue: Wanted[] = []
let running = 0

function next(): void {
  while (running < PARALLEL) {
    // Whatever scrolled into view last is what the person looks at.
    const entry = queue.pop()
    if (!entry) return
    running++
    entry.start()
    void entry.promise
      .catch(() => {})
      .finally(() => {
        running--
        next()
      })
  }
}

export const knownThumbnail = (item: Item) => kept.get(item.id) ?? null

/** Resolves with null if there is no picture that can be shown. */
export async function thumbnail(item: Item): Promise<Blob | null> {
  const known = kept.get(item.id)
  if (known !== undefined) {
    kept.delete(item.id)
    kept.set(item.id, known)
    return known
  }
  const kind = item.kinds.includes('thumbnail') ? 'thumbnail' : 'preview'
  if (!item.kinds.includes(kind)) return null
  const existing = wanted.get(item.id)
  if (existing) return existing.promise
  const controller = new AbortController()
  let start = () => {}
  const turn = new Promise<void>((resolve) => {
    start = resolve
  })
  const promise = (async () => {
    await turn
    try {
      const blob = await loadPicture(item, kind, controller.signal)
      kept.set(item.id, blob)
      const oldest = kept.keys().next()
      if (kept.size > KEPT && !oldest.done) kept.delete(oldest.value)
      return blob
    } finally {
      wanted.delete(item.id)
    }
  })()
  const entry: Wanted = { item, controller, promise, start }
  wanted.set(item.id, entry)
  queue.push(entry)
  next()
  return promise
}

/** The tile has left the screen before its picture was there. */
export function forget(item: Item): void {
  const entry = wanted.get(item.id)
  if (!entry) return
  const position = queue.indexOf(entry)
  if (position === -1) {
    entry.controller.abort()
    return
  }
  queue.splice(position, 1)
  wanted.delete(item.id)
}
