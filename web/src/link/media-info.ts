/** Reads date, camera and dimensions out of files that a guest wants to send. */
export interface MediaInfo {
  takenAt?: number
  tzOffset?: number
  make?: string
  model?: string
  width?: number
  height?: number
  durationMs?: number
}

export type ReadAt = (offset: number, length: number) => Promise<Uint8Array>

const viewOf = (bytes: Uint8Array) =>
  new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength)
const latin = (bytes: Uint8Array) => String.fromCharCode(...bytes)

const TYPE_SIZES: Record<number, number> = { 1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 7: 1, 9: 4, 10: 8 }

type Tags = Map<number, { type: number; count: number; at: number }>

function directory(view: DataView, base: number, offset: number, little: boolean): Tags {
  const tags: Tags = new Map()
  const start = base + offset
  if (start + 2 > view.byteLength) return tags
  const count = Math.min(view.getUint16(start, little), 1000)
  for (let i = 0; i < count; i++) {
    const entry = start + 2 + i * 12
    if (entry + 12 > view.byteLength) break
    const type = view.getUint16(entry + 2, little)
    const amount = view.getUint32(entry + 4, little)
    const size = (TYPE_SIZES[type] ?? 1) * amount
    const at = size <= 4 ? entry + 8 : base + view.getUint32(entry + 8, little)
    if (at + size <= view.byteLength) {
      tags.set(view.getUint16(entry, little), { type, count: amount, at })
    }
  }
  return tags
}

/** `tiff` starts with the byte order mark. */
export function readTiff(tiff: Uint8Array): MediaInfo {
  const view = viewOf(tiff)
  if (tiff.length < 8) return {}
  const little = view.getUint16(0) === 0x4949
  const text = (tags: Tags, tag: number) => {
    const entry = tags.get(tag)
    if (!entry || entry.type !== 2 || entry.count > 200) return ''
    const raw = latin(tiff.subarray(entry.at, entry.at + entry.count))
    return raw.split('\0')[0]?.trim() ?? ''
  }
  const number = (tags: Tags, tag: number) => {
    const entry = tags.get(tag)
    if (entry?.type === 3) return view.getUint16(entry.at, little)
    return entry?.type === 4 ? view.getUint32(entry.at, little) : undefined
  }
  const main = directory(view, 0, view.getUint32(4, little), little)
  const exifAt = number(main, 0x8769)
  const exif = exifAt === undefined ? new Map() : directory(view, 0, exifAt, little)

  const info: MediaInfo = {}
  const make = text(main, 0x010f)
  const model = text(main, 0x0110)
  if (make) info.make = make
  if (model) info.model = model
  const [width, height] = [number(main, 0x0100), number(main, 0x0101)]
  if (width && height) Object.assign(info, { width, height })
  const date = text(exif, 0x9003) || text(exif, 0x9004) || text(main, 0x0132)
  const zone = text(exif, 0x9011) || text(exif, 0x9010)
  return { ...info, ...readDate(date, zone) }
}

/** Dates in EXIF are local time. Without a zone the one of this device is the best guess. */
function readDate(date: string, zone: string): MediaInfo {
  const match = /^(\d{4}):(\d\d):(\d\d)[ T](\d\d):(\d\d):(\d\d)/.exec(date)
  if (!match || match[1] === '0000') return {}
  const [year = 0, month = 1, day = 1, hour = 0, minute = 0, second = 0] = match
    .slice(1)
    .map(Number)
  const utc = Date.UTC(year, month - 1, day, hour, minute, second)
  const offset = /^([+-])(\d\d):(\d\d)$/.exec(zone)
  if (offset) {
    const tzOffset = (Number(offset[2]) * 60 + Number(offset[3])) * (offset[1] === '-' ? -1 : 1)
    if (Math.abs(tzOffset) <= 1080) return { takenAt: utc - tzOffset * 60_000, tzOffset }
  }
  const local = new Date(year, month - 1, day, hour, minute, second)
  return { takenAt: local.getTime(), tzOffset: 0 - local.getTimezoneOffset() }
}

function find(bytes: Uint8Array, pattern: string, from = 0): number {
  const wanted = Array.from(pattern, (letter) => letter.charCodeAt(0))
  const [first = 0] = wanted
  for (let at = bytes.indexOf(first, from); at !== -1; at = bytes.indexOf(first, at + 1)) {
    if (wanted.every((byte, index) => bytes[at + index] === byte)) return at
  }
  return -1
}

/** `head` is the first megabyte. Cameras write their data there. */
export function readPicture(head: Uint8Array, mime: string): MediaInfo {
  if (mime === 'image/tiff') return readTiff(head)
  let info: MediaInfo = {}
  for (let at = find(head, 'Exif\0\0'); at !== -1; at = find(head, 'Exif\0\0', at + 6)) {
    const mark = latin(head.subarray(at + 6, at + 10))
    if (mark !== 'II*\0' && mark !== 'MM\0*') continue
    const { width: _w, height: _h, ...rest } = readTiff(head.subarray(at + 6))
    info = rest
    break
  }
  if (mime === 'image/heic' || mime === 'image/avif') {
    // The largest of several pictures inside is the photo, the others are tiles and previews.
    const view = viewOf(head)
    let [width, height] = [0, 0]
    for (let at = find(head, 'ispe'); at !== -1; at = find(head, 'ispe', at + 4)) {
      if (at + 16 > head.length) break
      const [w, h] = [view.getUint32(at + 8), view.getUint32(at + 12)]
      if (w * h > width * height && w <= 100_000 && h <= 100_000) [width, height] = [w, h]
    }
    if (width) Object.assign(info, { width, height })
  }
  return info
}

interface Box {
  kind: string
  body: number
  end: number
}

async function boxes(read: ReadAt, start: number, end: number): Promise<Box[]> {
  const found: Box[] = []
  let at = start
  while (at + 8 <= end && found.length < 1000) {
    const head = await read(at, Math.min(16, end - at))
    const view = viewOf(head)
    let size = view.getUint32(0)
    let body = at + 8
    if (size === 1 && head.length === 16) {
      size = Number(view.getBigUint64(8))
      body = at + 16
    } else if (size === 0) {
      size = end - at
    }
    if (at + size < body || at + size > end) break
    found.push({ kind: latin(head.subarray(4, 8)), body, end: at + size })
    at += size
  }
  return found
}

/** Seconds between 1904 and 1970. */
const EPOCH = 2_082_844_800

export async function readVideo(read: ReadAt, size: number): Promise<MediaInfo> {
  const info: MediaInfo = {}
  const moov = (await boxes(read, 0, size)).find((box) => box.kind === 'moov')
  if (!moov) return info
  for (const box of await boxes(read, moov.body, moov.end)) {
    if (box.kind === 'mvhd') {
      const bytes = await read(box.body, Math.min(32, box.end - box.body))
      const view = viewOf(bytes)
      const isLong = bytes[0] === 1
      if (bytes.length < (isLong ? 32 : 20)) continue
      const created = isLong ? Number(view.getBigUint64(4)) : view.getUint32(4)
      const scale = view.getUint32(isLong ? 20 : 12)
      const length = isLong ? Number(view.getBigUint64(24)) : view.getUint32(16)
      if (created > EPOCH) info.takenAt = (created - EPOCH) * 1000
      if (scale > 0) info.durationMs = Math.round((length / scale) * 1000)
    } else if (box.kind === 'trak' && !info.width) {
      const header = (await boxes(read, box.body, box.end)).find((child) => child.kind === 'tkhd')
      if (!header || header.end - header.body < 84) continue
      const view = viewOf(await read(header.end - 44, 44))
      const [width, height] = [view.getUint32(36) >> 16, view.getUint32(40) >> 16]
      // Turned by a quarter if the first value of the matrix is zero.
      const isTurned = view.getInt32(0) === 0 && view.getInt32(4) !== 0
      if (width && height) {
        Object.assign(info, isTurned ? { width: height, height: width } : { width, height })
      }
    }
  }
  return info
}
