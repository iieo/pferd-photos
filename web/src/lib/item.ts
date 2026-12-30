export type BlobKind = 'original' | 'thumbnail' | 'preview' | 'video_small'

/** One photo or video as the page shows it. Every value was checked, texts are plain text. */
export interface Item {
  id: string
  name: string
  mime: string
  isVideo: boolean
  takenAt: number
  tzOffset: number | null
  width: number
  height: number
  durationMs: number | null
  caption: string
  camera: string
  tiny: string | null
  size: number
  kinds: BlobKind[]
  live: { role: 'photo' | 'video'; partner: string } | null
}

export interface AlbumInfo {
  name: string
  description: string
  oldestFirst: boolean
  items: Item[]
  /** Videos of Live Photos by the ID of the photo. They are not part of `items`. */
  liveVideos: Map<string, Item>
  unreadable: number
}

/** IDs come from other people too, and must never be mixed up with something else. */
export const isId = (id: unknown): id is string =>
  typeof id === 'string' && /^[0-9a-f]{32}$/.test(id)

const KINDS = new Set<string>(['original', 'thumbnail', 'preview', 'video_small'])
export const isKind = (kind: unknown): kind is BlobKind =>
  typeof kind === 'string' && KINDS.has(kind)

export const isRecord = (value: unknown): value is Record<string, unknown> =>
  typeof value === 'object' && value !== null && !Array.isArray(value)

const cleaned = (value: unknown, max: number, keepLines = false) =>
  typeof value === 'string'
    ? Array.from(value.replaceAll(keepLines ? /[^\P{C}\n\u200D]/gu : /[^\P{C}\u200D]/gu, ''))
        .slice(0, max)
        .join('')
        .trim()
    : ''

const whole = (value: unknown, min: number, max: number) =>
  Number.isSafeInteger(value) && (value as number) >= min && (value as number) <= max
    ? (value as number)
    : null

export const readText = (record: Record<string, unknown>, field: string, max: number) =>
  cleaned(record[field], max, true)

/** Returns null if a required value is missing or impossible. */
export function readItem(id: string, metadata: unknown, kinds: BlobKind[]): Item | null {
  if (!isRecord(metadata)) return null
  const { media, camera, live, tiny, blobs } = metadata
  const takenAt = whole(metadata['taken_at'], -62_135_596_800_000, 253_402_300_799_000)
  const width = whole(metadata['width'], 0, 1_000_000)
  const height = whole(metadata['height'], 0, 1_000_000)
  const size = isRecord(blobs) ? whole(blobs['original'], 0, Number.MAX_SAFE_INTEGER) : null
  if (takenAt === null || width === null || height === null || size === null) return null
  if (media !== 'photo' && media !== 'video') return null
  const mime = metadata['mime']
  const make = isRecord(camera) ? cleaned(camera['make'], 100) : ''
  const model = isRecord(camera) ? cleaned(camera['model'], 100) : ''
  const lens = isRecord(camera) ? cleaned(camera['lens'], 100) : ''
  const body = model.toLowerCase().startsWith(make.toLowerCase()) ? model : `${make} ${model}`
  const isLive =
    isRecord(live) &&
    (live['role'] === 'photo' || live['role'] === 'video') &&
    isId(live['file_id']) &&
    live['file_id'] !== id
  return {
    id,
    name: cleaned(metadata['name'], 255) || id.slice(0, 8),
    mime: typeof mime === 'string' && /^[a-z]+\/[a-z0-9.+-]{1,80}$/.test(mime) ? mime : '',
    isVideo: media === 'video',
    takenAt,
    tzOffset: whole(metadata['tz_offset_min'], -1080, 1080),
    width,
    height,
    durationMs: whole(metadata['duration_ms'], 0, 2 ** 32),
    caption: cleaned(metadata['caption'], 4000, true),
    camera: [body.trim(), lens].filter(Boolean).join(', '),
    tiny: typeof tiny === 'string' && /^[\w-]{4,88}$/.test(tiny) ? tiny : null,
    size,
    kinds,
    live: isLive
      ? { role: live['role'] as 'photo' | 'video', partner: live['file_id'] as string }
      : null,
  }
}

/** Whether an encrypted file can have this content. One wrong size would break the ZIP of
 * the whole album. The numbers are those of the format: header, tag and chunks. */
export function isPossibleSize(size: number, stored: number): boolean {
  for (let log2 = 12; log2 <= 24; log2++) {
    if (72 + size + 16 * Math.max(1, Math.ceil(size / 2 ** log2)) === stored) return true
  }
  return false
}

/** Only if both name each other. Otherwise anybody could hide a video or attach it to many. */
export function pairLive(items: readonly Item[]): Map<string, Item> {
  const photos = new Map(items.filter((item) => !item.isVideo).map((item) => [item.id, item]))
  const videos = new Map<string, Item>()
  for (const item of items) {
    if (!item.isVideo || item.live?.role !== 'video') continue
    const { live } = photos.get(item.live.partner) ?? {}
    if (live?.role === 'photo' && live.partner === item.id) videos.set(item.live.partner, item)
  }
  return videos
}

/** Sorted, and without the videos that belong to a Live Photo. */
export function arrange(
  items: readonly Item[],
  liveVideos: ReadonlyMap<string, Item>,
  oldestFirst: boolean,
): Item[] {
  const hidden = new Set(liveVideos.values())
  const direction = oldestFirst ? 1 : -1
  const shown = items
    .filter((item) => !hidden.has(item))
    .map((item) => (liveVideos.has(item.id) ? item : { ...item, live: null }))
  // `toSorted` is missing on many televisions.
  // oxlint-disable-next-line unicorn/no-array-sort
  return shown.sort((a, b) => {
    const order = a.takenAt - b.takenAt || (a.id < b.id ? -1 : 1)
    return order * direction
  })
}

/** Average colour of a ThumbHash, shown until the picture is there. */
export function averageColor(tiny: string): string | null {
  try {
    const raw = atob(tiny.replaceAll('-', '+').replaceAll('_', '/'))
    const header = raw.charCodeAt(0) | (raw.charCodeAt(1) << 8) | (raw.charCodeAt(2) << 16)
    if (raw.length < 5) return null
    const l = (header & 63) / 63
    const p = ((header >> 6) & 63) / 31.5 - 1
    const q = ((header >> 12) & 63) / 31.5 - 1
    const blue = l - (2 / 3) * p
    const red = (3 * l - blue + q) / 2
    const part = (value: number) => Math.round(255 * Math.min(1, Math.max(0, value)))
    return `rgb(${part(red)} ${part(red - q)} ${part(blue)})`
  } catch {
    return null
  }
}
