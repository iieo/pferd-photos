import { toFailure } from '../lib/failure.ts'

/** Only this one file is the problem, the others can still be saved. */
export const isOnlyThisFile = (error: unknown) =>
  ['damaged', 'not_found', 'newer_version'].includes(toFailure(error).code)

const STEP = 1 << 20

/** The size of a ZIP is announced before it starts. A file that turns out to be broken is
 * therefore filled up with zeros and reported, so that all others arrive. */
export async function* filledUp(
  parts: AsyncIterable<Uint8Array>,
  size: number,
  onBroken: () => void,
): AsyncGenerator<Uint8Array> {
  let missing = size
  try {
    for await (const part of parts) {
      missing -= part.length
      yield part
    }
  } catch (error) {
    if (!isOnlyThisFile(error)) throw error
    onBroken()
    while (missing > 0) {
      const part = new Uint8Array(Math.min(STEP, missing))
      missing -= part.length
      yield part
    }
  }
}

const encoded = (text: string) => new TextEncoder().encode(text)

/** A name with exactly as many bytes that nobody takes for a saved photo, or null if there is
 * no room for one. `taken` has all names in small letters. */
export function brokenName(name: string, mark: string, taken: ReadonlySet<string>): string | null {
  const { length } = encoded(name)
  const letters = Array.from(name)
  // At least the ending and one letter in front of it have to stay.
  const shortest = Array.from(name.slice(name.lastIndexOf('.'))).length + 1
  for (let n = 1; n < 1000; n++) {
    const start = `${mark}${n === 1 ? '' : n} `
    let rest = letters
    while (encoded(start + rest.join('')).length > length) {
      if (rest.length <= shortest) return null
      rest = rest.slice(1)
    }
    const padding = '_'.repeat(length - encoded(start + rest.join('')).length)
    const result = start + padding + rest.join('')
    if (!taken.has(result.toLowerCase())) return result
  }
  return null
}
