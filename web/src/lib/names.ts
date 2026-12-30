/** Endings that a downloaded file may have. Everything else gets a harmless one. */
const ENDINGS: Record<string, string[]> = {
  'image/jpeg': ['jpg', 'jpeg', 'jpe'],
  'image/heic': ['heic', 'heif', 'hif'],
  'image/heif': ['heif', 'heic', 'hif'],
  'image/avif': ['avif'],
  'image/png': ['png'],
  'image/webp': ['webp'],
  'image/gif': ['gif'],
  'image/tiff': ['tif', 'tiff'],
  'image/x-adobe-dng': ['dng'],
  'video/mp4': ['mp4', 'm4v'],
  'video/quicktime': ['mov', 'qt'],
  'video/webm': ['webm'],
  'video/x-matroska': ['mkv'],
}
const RAW = ['dng', 'cr2', 'cr3', 'nef', 'arw', 'raf', 'orf', 'rw2', 'pef', 'srw', 'bmp', 'jxl', 'avi']
const ALLOWED = new Set([...Object.values(ENDINGS).flat(), ...RAW])
const RESERVED = /^(con|prn|aux|nul|com\d|lpt\d)$/i
const LONGEST = 120

export const isMedia = (mime: string) => mime in ENDINGS

/** Names come from other people. They must not leave the folder, start a program or
 * look like something else. */
export function safeName(name: string, mime: string): string {
  const cleaned = name
    .normalize('NFC')
    // Control characters and those that change the direction of text.
    .replaceAll(/[\p{Cc}\p{Cf}\p{Co}\p{Cn}\p{Zl}\p{Zp}\p{Cs}]/gu, '')
    .replaceAll(/[/\\:*?"<>|%~$`]/g, '_')
    .trim()
  const dot = cleaned.lastIndexOf('.')
  const ending = dot > 0 ? cleaned.slice(dot + 1).toLowerCase() : ''
  const keep = ALLOWED.has(ending)
  let stem = (keep ? cleaned.slice(0, dot) : cleaned).replaceAll(/^[.\s]+|[.\s]+$/g, '')
  stem = Array.from(stem).slice(0, LONGEST).join('').trimEnd()
  if (!stem || RESERVED.test(stem.split('.')[0] ?? '')) stem = `Foto ${stem}`.trim()
  const last = keep ? cleaned.slice(dot + 1) : (ENDINGS[mime]?.[0] ?? 'bin')
  return `${stem}.${last}`
}

/** Adds numbers, because two cameras often use the same name. */
export function uniqueNames(names: readonly string[]): string[] {
  const used = new Set<string>()
  // Counting from the start again takes minutes with thousands of equal names.
  const numbers = new Map<string, number>()
  return names.map((name) => {
    const dot = name.lastIndexOf('.')
    const key = name.toLowerCase()
    let n = numbers.get(key) ?? 2
    let result = name
    while (used.has(result.toLowerCase())) {
      result = `${name.slice(0, dot)} (${n++})${name.slice(dot)}`
    }
    numbers.set(key, n)
    used.add(result.toLowerCase())
    return result
  })
}

export function attachment(name: string): string {
  const ascii = name.replaceAll(/[^\x20-\x7E]|["\\%]/g, '_')
  const encoded = encodeURIComponent(name).replaceAll(
    /['()*]/g,
    (letter) => `%${letter.charCodeAt(0).toString(16).toUpperCase()}`,
  )
  return `attachment; filename="${ascii}"; filename*=UTF-8''${encoded}`
}
