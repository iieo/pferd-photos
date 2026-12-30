/** Checks a file of a guest and makes the small pictures. */
import { h } from '../lib/dom.ts'
import { sniff } from '../lib/sniff.ts'
import { type MediaInfo, type ReadAt, readPicture, readVideo } from './media-info.ts'

export type Rejection =
  | 'rejectFormat'
  | 'rejectLarge'
  | 'rejectSpace'
  | 'rejectFull'
  | 'rejectEmpty'
  | 'rejectUnreadable'

export class Rejected extends Error {
  readonly reason: Rejection

  constructor(reason: Rejection) {
    super(reason)
    this.reason = reason
  }
}

export interface Prepared {
  metadata: Record<string, unknown>
  thumbnail: Blob | null
  preview: Blob | null
}

/** Exactly the formats from which `photo-core` removes the location. */
const PICTURES = [
  'image/jpeg',
  'image/png',
  'image/gif',
  'image/webp',
  'image/avif',
  'image/heic',
  'image/tiff',
]
const VIDEOS = ['video/mp4', 'video/quicktime']
const THUMBNAIL = 512
const PREVIEW = 2048
const PATIENCE = 15_000

type Source = HTMLImageElement | HTMLVideoElement

async function shrink(source: Source, width: number, height: number, longest: number) {
  const scale = Math.min(1, longest / Math.max(width, height))
  const canvas = h('canvas', {
    properties: {
      width: Math.max(1, Math.round(width * scale)),
      height: Math.max(1, Math.round(height * scale)),
    },
  })
  const context = canvas.getContext('2d')
  if (!context) return null
  // Transparent pictures would turn black in a JPEG.
  context.fillStyle = '#fff'
  context.fillRect(0, 0, canvas.width, canvas.height)
  context.drawImage(source, 0, 0, canvas.width, canvas.height)
  const blob = await new Promise<Blob | null>((resolve) => {
    canvas.toBlob(resolve, 'image/jpeg', 0.82)
  })
  // Frees the memory right away, phones have little of it.
  canvas.width = 0
  return blob
}

const event = (target: EventTarget, name: string) =>
  new Promise<void>((resolve, reject) => {
    target.addEventListener(name, () => resolve(), { once: true })
    target.addEventListener('error', () => reject(new Error(name)), { once: true })
    setTimeout(() => reject(new Error('timeout')), PATIENCE)
  })

interface Pictures {
  width: number
  height: number
  thumbnail: Blob | null
  preview: Blob | null
}

async function pictures(source: Source, width: number, height: number): Promise<Pictures> {
  return {
    width,
    height,
    thumbnail: await shrink(source, width, height, THUMBNAIL),
    preview: await shrink(source, width, height, PREVIEW),
  }
}

/** Null if this browser does not understand the file. The owner's app makes them then. */
async function render(file: File, type: string): Promise<Pictures | null> {
  const url = URL.createObjectURL(new Blob([file], { type }))
  const isVideo = type.startsWith('video/')
  const element = isVideo
    ? h('video', { properties: { muted: true, playsInline: true, preload: 'auto' } })
    : h('img')
  try {
    if (element instanceof HTMLVideoElement) {
      const loaded = event(element, 'loadeddata')
      element.src = url
      await loaded
      // The very first picture is often black.
      const moved = event(element, 'seeked')
      element.currentTime = Math.min(0.5, element.duration / 2 || 0)
      await moved
      if (!element.videoWidth) return null
      return await pictures(element, element.videoWidth, element.videoHeight)
    }
    element.src = url
    await element.decode()
    return await pictures(element, element.naturalWidth, element.naturalHeight)
  } catch {
    return null
  } finally {
    element.removeAttribute('src')
    URL.revokeObjectURL(url)
  }
}

export async function prepare(file: File, largest: number): Promise<Prepared> {
  if (file.size === 0) throw new Rejected('rejectEmpty')
  if (file.size > largest) throw new Rejected('rejectLarge')
  const read: ReadAt = async (offset, length) =>
    new Uint8Array(await file.slice(offset, offset + length).arrayBuffer())
  let type: string | null
  let info: MediaInfo
  let isVideo: boolean
  try {
    type = sniff(await read(0, 64))
    isVideo = type !== null && VIDEOS.includes(type)
    if (type === null || (!isVideo && !PICTURES.includes(type))) throw new Rejected('rejectFormat')
    info = isVideo ? await readVideo(read, file.size) : readPicture(await read(0, 1 << 20), type)
  } catch (error) {
    throw error instanceof Rejected ? error : new Rejected('rejectUnreadable')
  }
  const shown = await render(file, type)
  const width = shown?.width ?? info.width
  const height = shown?.height ?? info.height
  if (!width || !height) throw new Rejected('rejectUnreadable')
  const takenAt = info.takenAt ?? file.lastModified
  const camera = Object.fromEntries(
    Object.entries({ make: info.make, model: info.model }).filter(([, value]) => value),
  )
  return {
    metadata: {
      name: file.name.slice(0, 255) || 'Foto',
      mime: type,
      media: isVideo ? 'video' : 'photo',
      taken_at: Math.round(takenAt),
      tz_offset_min: info.tzOffset ?? 0 - new Date(takenAt).getTimezoneOffset(),
      width,
      height,
      ...(info.durationMs === undefined ? {} : { duration_ms: info.durationMs }),
      ...(Object.keys(camera).length > 0 ? { camera } : {}),
    },
    thumbnail: shown?.thumbnail ?? null,
    preview: shown?.preview ?? null,
  }
}
