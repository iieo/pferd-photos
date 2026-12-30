import { Blocks } from './blocks.ts'
import { h } from './dom.ts'
import { type Failure, isAborted, toFailure } from './failure.ts'
import type { BlobKind, Item } from './item.ts'
import { type Stream, canStream, openStream } from './stream.ts'
import { loadBlob, vault } from './vault.ts'
import { sniff } from './sniff.ts'

const SHOWN = ['video/mp4', 'video/quicktime', 'video/webm']
/** Without a service worker a video has to fit into the memory. */
const LARGEST_IN_MEMORY = 200e6
const PIECE = 2 << 20

export interface Player {
  element: HTMLVideoElement
  /** Resolves as soon as the video can start. */
  ready: Promise<void>
  close: () => void
}

/** Tries the small version first, it starts and jumps fast everywhere. `onBroken` gets the next attempt if a
 * video breaks after it had started. */
export function createPlayer(
  item: Item,
  properties: Partial<HTMLVideoElement>,
  onBroken: (next: Promise<void>) => void,
): Player {
  const element = h('video', { properties: { playsInline: true, preload: 'auto', ...properties } })
  const controller = new AbortController()
  const { signal } = controller
  let release = () => {}

  async function address(kind: BlobKind): Promise<string> {
    const size = await vault.size([item.id, kind], { signal })
    const blocks = new Blocks(size, (from, to, stop) =>
      vault.read([item.id, kind, from, to], { signal: stop }),
    )
    let type: string | null = null
    for await (const start of blocks.read(0, Math.min(size, 64), signal)) type = sniff(start)
    if (type === null || !SHOWN.includes(type)) throw new Error('not a video')
    // Browsers play QuickTime if they know what is inside, but only under the other name.
    const shownType = type === 'video/quicktime' ? 'video/mp4' : type
    if (await canStream()) {
      const stream: Stream = openStream({
        size,
        type: shownType,
        piece: PIECE,
        read: (from, to, stop) => blocks.read(from, to, stop),
      })
      release = () => {
        stream.close()
        blocks.stop()
      }
      return stream.url
    }
    if (size > LARGEST_IN_MEMORY) throw new Error('too large')
    const url = URL.createObjectURL(await loadBlob(item, kind, shownType, signal))
    release = () => URL.revokeObjectURL(url)
    return url
  }

  async function attempt(kind: BlobKind): Promise<void> {
    release()
    release = () => {}
    const src = await address(kind)
    if (signal.aborted) {
      release()
      return
    }
    await new Promise<void>((resolve, reject) => {
      // Phones may load nothing beyond the metadata before someone taps.
      const settle = (event: Event) => {
        element.removeEventListener('loadedmetadata', settle)
        element.removeEventListener('error', settle)
        // Without a picture only the sound was understood.
        if (event.type === 'loadedmetadata' && element.videoWidth > 0) resolve()
        else reject(new Error('cannot play'))
      }
      element.addEventListener('loadedmetadata', settle)
      element.addEventListener('error', settle)
      signal.addEventListener('abort', () => reject(new DOMException('', 'AbortError')), {
        once: true,
      })
      element.src = src
      element.load()
    })
  }

  async function firstOf(kinds: BlobKind[]): Promise<void> {
    let problem: Failure | null = null
    for (const [index, kind] of kinds.entries()) {
      try {
        await attempt(kind)
        // Some files only turn out to be unreadable while they play.
        element.addEventListener(
          'error',
          () => {
            if (!signal.aborted) onBroken(firstOf(kinds.slice(index + 1)))
          },
          { once: true, signal },
        )
        return
      } catch (error) {
        if (signal.aborted || isAborted(error)) throw error
        problem = toFailure(error)
        if (problem.code === 'offline' || problem.code === 'not_found') break
      }
    }
    throw problem ?? toFailure(null)
  }
  const all: BlobKind[] = ['video_small', 'original']
  const ready = firstOf(all.filter((kind) => item.kinds.includes(kind)))

  return {
    element,
    ready,
    close: () => {
      controller.abort()
      element.pause()
      element.removeAttribute('src')
      element.load()
      release()
    },
  }
}
