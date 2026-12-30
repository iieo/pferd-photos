const text = (bytes: Uint8Array, start: number, end: number) =>
  String.fromCharCode(...bytes.subarray(start, end))

/** The type by content. What this does not know is never shown, above all SVG and HTML. */
export function sniff(bytes: Uint8Array): string | null {
  if (bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) return 'image/jpeg'
  if (text(bytes, 0, 8) === '\x89PNG\r\n\x1A\n') return 'image/png'
  if (text(bytes, 0, 4) === 'RIFF' && text(bytes, 8, 12) === 'WEBP') return 'image/webp'
  if (/^GIF8[79]a/.test(text(bytes, 0, 6))) return 'image/gif'
  if (['II*\0', 'MM\0*'].includes(text(bytes, 0, 4))) return 'image/tiff'
  if (text(bytes, 0, 4) === '\x1A\x45\xDF\xA3') return 'video/webm'
  if (text(bytes, 4, 8) === 'ftyp') {
    const length = Math.min(
      new DataView(bytes.buffer, bytes.byteOffset).getUint32(0),
      bytes.length,
      64,
    )
    const brands = [text(bytes, 8, 12)]
    for (let at = 16; at + 4 <= length; at += 4) brands.push(text(bytes, at, at + 4))
    const has = (...names: string[]) => brands.some((brand) => names.includes(brand))
    if (has('avif', 'avis')) return 'image/avif'
    if (has('heic', 'heix', 'hevc', 'heim', 'heis', 'mif1', 'msf1')) return 'image/heic'
    return brands[0] === 'qt  ' ? 'video/quicktime' : 'video/mp4'
  }
  // QuickTime files of old cameras start without `ftyp`.
  if (['moov', 'mdat', 'wide'].includes(text(bytes, 4, 8))) return 'video/quicktime'
  return null
}

/** What a thumbnail or preview may have at most. Whoever adds photos could otherwise make every
 * visitor load and unpack gigabytes. */
export const largestPicture = (kind: 'thumbnail' | 'preview') =>
  kind === 'thumbnail' ? { bytes: 2e6, pixels: 4e6 } : { bytes: 20e6, pixels: 50e6 }
/** Cameras of phones reach 200 megapixels. */
export const LARGEST_ORIGINAL_PIXELS = 210e6

/** Pictures that at least one browser shows. */
export const isPicture = (mime: string | null): mime is string =>
  mime !== null &&
  ['image/jpeg', 'image/png', 'image/webp', 'image/gif', 'image/avif', 'image/heic'].includes(mime)
