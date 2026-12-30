/** Number of pixels a picture unpacks to, or 0 if this cannot tell. A small file can become
 * gigabytes in memory, and one of those would close the page of every visitor. */
export function pixels(bytes: Uint8Array, type: string): number {
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength)
  try {
    if (type === 'image/png') return view.getUint32(16) * view.getUint32(20)
    if (type === 'image/gif') return view.getUint16(6, true) * view.getUint16(8, true)
    if (type === 'image/jpeg') return jpeg(view)
    if (type === 'image/webp') return webp(view)
    return largestInside(view)
  } catch {
    // Too short.
    return 0
  }
}

function jpeg(view: DataView): number {
  for (let at = 2; ; ) {
    if (view.getUint8(at) !== 0xff) return 0
    const marker = view.getUint8(at + 1)
    if (marker === 0xff) {
      at++
      continue
    }
    // Start of a frame. Four numbers in between mean something else.
    if (marker >= 0xc0 && marker <= 0xcf && ![0xc4, 0xc8, 0xcc].includes(marker)) {
      return view.getUint16(at + 5) * view.getUint16(at + 7)
    }
    at += 2 + view.getUint16(at + 2)
  }
}

function webp(view: DataView): number {
  const kind = view.getUint8(15)
  // VP8X, VP8L, and VP8 with a space.
  if (kind === 0x58) {
    const [width, height] = [24, 27].map(
      (at) => (view.getUint16(at, true) | (view.getUint8(at + 2) << 16)) + 1,
    )
    return (width ?? 0) * (height ?? 0)
  }
  if (kind === 0x4c) {
    const packed = view.getUint32(21, true)
    return ((packed & 0x3fff) + 1) * (((packed >>> 14) & 0x3fff) + 1)
  }
  return (view.getUint16(26, true) & 0x3fff) * (view.getUint16(28, true) & 0x3fff)
}

/** HEIC and AVIF name the size of every picture inside in a box `ispe`. */
function largestInside(view: DataView): number {
  let largest = 0
  for (let at = 0; at + 16 <= Math.min(view.byteLength, 1 << 20); at++) {
    if (view.getUint8(at) === 0x69 && view.getUint32(at) === 0x69737065) {
      largest = Math.max(largest, view.getUint32(at + 8) * view.getUint32(at + 12))
    }
  }
  return largest
}
