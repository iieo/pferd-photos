export interface Limits {
  files: number
  bytes: number
}

/** Fills packs in order. A file that is too large for any pack goes into `left`. */
export function makePacks<T extends { size: number }>(
  items: readonly T[],
  { files, bytes }: Limits,
): { packs: T[][]; left: T[] } {
  const packs: T[][] = []
  const left: T[] = []
  let current: T[] = []
  let used = 0
  for (const item of items) {
    if (item.size > bytes) {
      left.push(item)
      continue
    }
    if (current.length >= files || used + item.size > bytes) {
      packs.push(current)
      current = []
      used = 0
    }
    current.push(item)
    used += item.size
  }
  if (current.length > 0) packs.push(current)
  return { packs, left }
}
