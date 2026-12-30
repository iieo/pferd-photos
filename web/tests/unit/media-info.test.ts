import { existsSync } from 'node:fs'
import { readFile } from 'node:fs/promises'
import { join } from 'node:path'

import { describe, expect, test } from 'vitest'

import { type ReadAt, readPicture, readVideo } from '../../src/link/media-info.ts'

const folder = join(import.meta.dirname, '../.fixtures')
const reader =
  (content: Uint8Array): ReadAt =>
  (offset, length) =>
    Promise.resolve(content.slice(offset, offset + length))

describe.skipIf(!existsSync(join(folder, 'done')))('files with a location', () => {
  test('date and camera of a photo', async () => {
    const content = new Uint8Array(await readFile(join(folder, 'gps.jpg')))
    expect(readPicture(content, 'image/jpeg')).toEqual({
      make: 'Testcam',
      model: 'Testcam 5',
      takenAt: Date.UTC(2026, 5, 14, 9, 42),
      tzOffset: 120,
    })
  })

  test('date and size of a video', async () => {
    const content = new Uint8Array(await readFile(join(folder, 'gps.mp4')))
    expect(await readVideo(reader(content), content.length)).toEqual({
      takenAt: Date.UTC(2026, 5, 14, 9, 42),
      durationMs: 3000,
      width: 320,
      height: 180,
    })
  })
})

test('damaged files give nothing instead of an error', async () => {
  const noise = Uint8Array.from({ length: 4000 }, (_, i) => (i * 7919) % 256)
  const exif = new Uint8Array([...new TextEncoder().encode('Exif\0\0II*\0'), 255, 255, 255, 127])
  expect(readPicture(exif, 'image/jpeg')).toEqual({})
  expect(readPicture(noise, 'image/heic')).toEqual({})
  expect(await readVideo(reader(noise), noise.length)).toEqual({})
})
