import { downloadZip } from 'client-zip'
import { describe, expect, test } from 'vitest'

import { dayKey, dayTitle, duration } from '../../src/lib/dates.ts'
import { pickLanguage, t } from '../../src/lib/i18n.ts'
import { arrange, averageColor, isPossibleSize, pairLive, readItem } from '../../src/lib/item.ts'
import { failureFor } from '../../src/lib/api.ts'
import { Failure, toFailure } from '../../src/lib/failure.ts'
import { attachment, safeName, uniqueNames } from '../../src/lib/names.ts'
import { parseRange } from '../../src/lib/range.ts'
import { webAddress } from '../../src/lib/server.ts'
import { pixels } from '../../src/lib/pixels.ts'
import { isPicture, sniff } from '../../src/lib/sniff.ts'
import { brokenName, filledUp } from '../../src/link/broken.ts'
import { makePacks } from '../../src/link/packs.ts'
import { clamp, fit, zoomAt } from '../../src/link/zoom.ts'

const bytes = (text: string) => Uint8Array.from(text, (letter) => letter.charCodeAt(0))

describe('file names', () => {
  test.each([
    ['../../etc/passwd', 'image/jpeg', '_.._etc_passwd.jpg'],
    ['IMG_0042.HEIC', 'image/heic', 'IMG_0042.HEIC'],
    ['böse\u202Egpj.exe', 'image/jpeg', 'bösegpj.exe.jpg'],
    ['a.html', 'text/html', 'a.html.bin'],
    ['CON.jpg', 'image/jpeg', 'Foto CON.jpg'],
    ['.htaccess', 'image/png', 'htaccess.png'],
    ['C:\\x\\y.mov', 'video/quicktime', 'C__x_y.mov'],
    ['', 'image/jpeg', 'Foto.jpg'],
    ['a\r\nb".jpg', 'image/jpeg', 'ab_.jpg'],
  ])('%j becomes harmless', (name, mime, expected) => {
    expect(safeName(name, mime)).toBe(expected)
  })

  test('long names keep their ending', () => {
    expect(safeName(`${'ä'.repeat(400)}.jpg`, 'image/jpeg')).toBe(`${'ä'.repeat(120)}.jpg`)
  })

  test('the same name appears once, whatever its case', () => {
    expect(uniqueNames(['a.jpg', 'A.jpg', 'a.jpg', 'a (2).jpg'])).toEqual([
      'a.jpg',
      'A (2).jpg',
      'a (3).jpg',
      'a (2) (2).jpg',
    ])
  })

  test('thousands of equal names take no longer than others', () => {
    const start = performance.now()
    const names = uniqueNames([
      ...Array.from({ length: 20_000 }, (_, i) => `a (${i}).jpg`),
      ...Array.from({ length: 20_000 }, () => 'A.jpg'),
    ])
    expect(performance.now() - start).toBeLessThan(2000)
    expect(new Set(names.map((name) => name.toLowerCase())).size).toBe(40_000)
  })

  test('header for downloads', () => {
    expect(attachment(`Grüße'(1).zip`)).toBe(
      `attachment; filename="Gr__e'(1).zip"; filename*=UTF-8''Gr%C3%BC%C3%9Fe%27%281%29.zip`,
    )
  })
})

describe('types by content', () => {
  test.each([
    ['\xFF\xD8\xFF\xE0', 'image/jpeg'],
    ['\0\0\0\x18ftypheic\0\0\0\0mif1heic', 'image/heic'],
    ['\0\0\0\x1Cftypmif1\0\0\0\0mif1avif', 'image/avif'],
    ['\0\0\0\x14ftypqt  \0\0\0\0qt  ', 'video/quicktime'],
    ['\0\0\0\x18ftypisom\0\0\0\0mp42', 'video/mp4'],
    ['<svg xmlns="http://www.w3.org/2000/svg">', null],
    ['<!doctype html><script>', null],
    ['', null],
  ])('%j', (start, expected) => {
    expect(sniff(bytes(start))).toBe(expected)
  })

  test('neither SVG nor unknown types are pictures', () => {
    expect(isPicture('image/svg+xml')).toBe(false)
    expect(isPicture(null)).toBe(false)
  })
})

describe('ranges', () => {
  test.each([
    [null, { start: 0, end: 100, partial: false }],
    ['bytes=0-', { start: 0, end: 100, partial: true }],
    ['bytes=0-1', { start: 0, end: 2, partial: true }],
    ['bytes=90-500', { start: 90, end: 100, partial: true }],
    ['bytes=-10', { start: 90, end: 100, partial: true }],
    ['bytes=100-', null],
    ['bytes=-0', null],
    ['bytes=5-2', null],
    ['bytes=0-1,5-6', { start: 0, end: 100, partial: false }],
  ])('%s', (header, expected) => {
    expect(parseRange(header, 100)).toEqual(expected)
  })
})

describe('metadata', () => {
  const metadata = {
    v: 1,
    name: 'a.jpg',
    mime: 'image/jpeg',
    media: 'photo',
    taken_at: 1000,
    width: 4,
    height: 3,
    blobs: { original: 10 },
  }

  test('complete', () => {
    const item = readItem('1', { ...metadata, tz_offset_min: 9999, tiny: '<b>' }, ['original'])
    expect(item).toMatchObject({ name: 'a.jpg', tzOffset: null, tiny: null, size: 10 })
  })

  test.each(['taken_at', 'width', 'media', 'blobs'])('without %s it is dropped', (field) => {
    expect(readItem('1', { ...metadata, [field]: undefined }, ['original'])).toBeNull()
  })

  test('a location is never passed on, even if somebody put one there', () => {
    const item = readItem(
      '1',
      { ...metadata, location: { place: 'Geheimort' }, private: 'x' },
      ['original'],
    )
    expect(JSON.stringify(item)).not.toMatch(/Geheimort|private|location/)
  })

  test('a Live Photo appears once', () => {
    const item = (id: string, change: object) => {
      const result = readItem(id, { ...metadata, ...change }, ['original'])
      if (!result) throw new Error('invalid')
      return result
    }
    const [a, b, c] = ['a', 'b', 'c'].map((letter) => letter.repeat(32)) as [string, string, string]
    const still = item(a, { live: { role: 'photo', file_id: b } })
    const moving = item(b, { media: 'video', live: { role: 'video', file_id: a } })
    const shown = (...items: (typeof still)[]) => arrange(items, pairLive(items), false)
    expect(shown(moving, still)).toEqual([still])
    expect(pairLive([moving, still]).get(a)).toBe(moving)
    expect(shown(moving)).toEqual([{ ...moving, live: null }])
    // Naming the photo or video of somebody else changes nothing for them.
    const foreignVideo = item(c, { media: 'video', live: { role: 'video', file_id: a } })
    const foreignPhoto = item(c, { live: { role: 'photo', file_id: b } })
    for (const foreign of [foreignVideo, foreignPhoto]) {
      expect(pairLive([foreign, moving, still])).toEqual(new Map([[a, moving]]))
      expect(shown(foreign, moving, still)).toHaveLength(2)
    }
    for (const name of ['constructor', '__proto__', 'toString', a.toUpperCase(), c]) {
      expect(item(c, { live: { role: 'photo', file_id: name } }).live).toBeNull()
    }
  })

  test('a wrong size is noticed', () => {
    expect(isPossibleSize(0, 88)).toBe(true)
    expect(isPossibleSize(300_000, 72 + 300_000 + 32)).toBe(true)
    expect(isPossibleSize(300_001, 72 + 300_000 + 32)).toBe(false)
    expect(isPossibleSize(9e15, 1000)).toBe(false)
  })

  test('the size of a picture is known before it is unpacked', () => {
    const png = new Uint8Array(24)
    new DataView(png.buffer).setUint32(16, 30_000)
    new DataView(png.buffer).setUint32(20, 20_000)
    expect(pixels(png, 'image/png')).toBe(6e8)
    const jpeg = [0xff, 0xd8, 0xff, 0xe0, 0, 4, 1, 1, 0xff, 0xc2, 0, 17, 8, 0x75, 0x30, 0x4e, 0x20]
    expect(pixels(Uint8Array.from(jpeg), 'image/jpeg')).toBe(6e8)
    expect(pixels(Uint8Array.from(jpeg.slice(0, 9)), 'image/jpeg')).toBe(0)
    expect(pixels(Uint8Array.from([0xff, 0xd8, 1]), 'image/jpeg')).toBe(0)
  })

  test('average colour', () => {
    expect(averageColor('VQgSHYA3')).toMatch(/^rgb\(\d+ \d+ \d+\)$/)
    expect(averageColor('AA')).toBeNull()
  })
})

test('days follow the clock where the photo was taken', () => {
  const late = { takenAt: Date.UTC(2026, 5, 14, 23, 30), tzOffset: 60 }
  expect(dayKey(late)).toBe('2026-06-15')
  expect(dayKey({ ...late, tzOffset: 0 })).toBe('2026-06-14')
  expect(dayTitle(late, new Date(2026, 1))).not.toContain('2026')
  expect(dayTitle(late, new Date(2027, 1))).toContain('2026')
  expect(dayKey({ takenAt: -2e12, tzOffset: 0 })).toBe('1906-08-16')
  expect([duration(42_000), duration(3_723_000)]).toEqual(['0:42', '1:02:03'])
})

test('packs keep the order and leave out what is too large', () => {
  const sizes = [30, 30, 50, 101, 10].map((size) => ({ size }))
  const { packs, left } = makePacks(sizes, { files: 2, bytes: 100 })
  expect(packs.map((pack) => pack.map(({ size }) => size))).toEqual([[30, 30], [50, 10]])
  expect(left).toEqual([{ size: 101 }])
})

test('zooming keeps the point under the finger and the picture on the screen', () => {
  const zoomed = zoomAt({ scale: 1, x: 0, y: 0 }, 2, { x: 50, y: 20 })
  expect(zoomed).toEqual({ scale: 2, x: -50, y: -20 })
  const stage = { width: 100, height: 100 }
  const shown = fit(stage, { width: 400, height: 200 })
  expect(shown).toEqual({ width: 100, height: 50 })
  expect(clamp({ scale: 2, x: 400, y: 400 }, stage, shown)).toEqual({ scale: 2, x: 50, y: 0 })
  expect(clamp({ scale: 0.2, x: 9, y: 9 }, stage, shown)).toEqual({ scale: 1, x: 0, y: 0 })
})

test('language and texts', () => {
  expect(pickLanguage(['fr-FR', 'de-AT'])).toBe('de')
  expect(pickLanguage(['fr'])).toBe('en')
  expect(t('position', { i: 1, n: 2 })).toMatch(/1.*2/)
})

test('answers of the server', () => {
  const code = (status: number) => failureFor(status, null).code
  // Both mean: the same request may be sent again.
  expect([code(408), code(503)]).toEqual(['server', 'server'])
  expect(failureFor(429, '30')).toMatchObject({ code: 'rate_limited', retryAfter: 30 })
  expect(toFailure(new Error('owner_mismatch')).code).toBe('owner_mismatch')
})

test('only web addresses become links', () => {
  expect(webAddress('javascript:alert(1)')).toBeNull()
  expect(webAddress('https://example.org/a')).toBe('https://example.org/a')
})

test('the ZIP library writes what it promises', async () => {
  const { length } = new Uint8Array(await downloadZip([{ name: 'a', input: 'b' }]).arrayBuffer())
  expect(length).toBeGreaterThan(100)
})

describe('one broken file in a ZIP', () => {
  async function* failing(code: 'damaged' | 'offline') {
    yield bytes('abc')
    throw new Failure(code)
  }
  const collect = async (parts: AsyncIterable<Uint8Array>) => {
    let all = ''
    for await (const part of parts) all += String.fromCharCode(...part)
    return all
  }

  test('keeps its size and is reported', async () => {
    let reports = 0
    expect(await collect(filledUp(failing('damaged'), 5, () => reports++))).toBe('abc\0\0')
    expect(reports).toBe(1)
  })

  test('gets a name of the same length that nobody overlooks', () => {
    const rename = (name: string, ...taken: string[]) => brokenName(name, 'KAPUTT', new Set(taken))
    expect(rename('IMG_0042.jpg')).toBe('KAPUTT 2.jpg')
    expect(rename('IMG_00042.jpg', 'kaputt 42.jpg')).toBe('KAPUTT2 2.jpg')
    expect(rename('a.jpg')).toBeNull()
    for (const name of ['Grüße aus Köln.jpg', '🐎🐎🐎🐎 am See.heic', 'x'.repeat(120) + '.mov']) {
      const result = rename(name)
      expect(result).toMatch(/^KAPUTT .*\.\w+$/)
      expect(Buffer.byteLength(result ?? '')).toBe(Buffer.byteLength(name))
    }
  })

  test('a lost connection still stops everything', async () => {
    await expect(collect(filledUp(failing('offline'), 5, () => {}))).rejects.toThrow('offline')
  })
})
