/** What a video player asks for, as `[start, end)`. Null means there is no such part. */
export function parseRange(
  header: string | null,
  size: number,
): { start: number; end: number; partial: boolean } | null {
  const match = /^bytes=(\d*)-(\d*)$/.exec(header?.trim() ?? '')
  if (!match || (match[1] === '' && match[2] === '')) return { start: 0, end: size, partial: false }
  const [, from = '', to = ''] = match
  if (from === '') {
    const length = Math.min(Number(to), size)
    return length === 0 ? null : { start: size - length, end: size, partial: true }
  }
  const start = Number(from)
  const end = to === '' ? size : Math.min(Number(to) + 1, size)
  return start >= size || start >= end ? null : { start, end, partial: true }
}
