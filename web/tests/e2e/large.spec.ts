/** The page gets 5,000 photos in all three browsers: a few real ones, repeated with other IDs
 * and days between the worker and the page. Every thumbnail is still loaded and decrypted.
 * Depends on how busy the computer is, so it only runs with PHOTOS_LARGE=1. */
import { appendFileSync, copyFileSync, mkdirSync } from 'node:fs'

import { chromium, firefox, webkit } from '@playwright/test'

import { JUNE, expect, fixture, photo, test } from './owner.ts'

const COUNT = 5000
const REAL = 120
test.skip(!process.env['PHOTOS_LARGE'], 'only on request')
test.skip(({ browserName }) => browserName !== 'chromium', 'starts the others itself')

function repeat([count = 0, newest = 0]: number[]) {
  interface Item {
    id: string
    takenAt: number
  }
  const data = Object.getOwnPropertyDescriptor(MessageEvent.prototype, 'data')
  Object.defineProperty(MessageEvent.prototype, 'data', {
    get(this: MessageEvent) {
      const message = data?.get?.call(this) as { value?: { items?: Item[] } } | undefined
      const items = message?.value?.items
      if (items && items.length < count) {
        const real = [...items]
        items.length = 0
        for (let i = 0; i < count; i++) {
          const item = real[i % real.length]
          if (!item) break
          const day = Math.floor(Math.sqrt(i))
          items.push({ ...item, id: `${item.id}#${i}`, takenAt: newest - day * 86_400_000 - i })
        }
      }
      return message
    },
  })
  const plain = (value: unknown): unknown => {
    if (typeof value === 'string') return value.replace(/#\d+$/, '')
    if (Array.isArray(value)) return value.map(plain)
    if (value && Object.getPrototypeOf(value) === Object.prototype) {
      return Object.fromEntries(Object.entries(value).map(([key, entry]) => [key, plain(entry)]))
    }
    return value
  }
  // oxlint-disable-next-line typescript/unbound-method
  Worker.prototype.postMessage = new Proxy(Worker.prototype.postMessage, {
    apply: (send, worker, [message, ...rest]) =>
      Reflect.apply(send, worker, [plain(message), ...rest]),
  })
}

test('5,000 photos stay smooth', async ({ owner }, info) => {
  test.setTimeout(600_000)
  mkdirSync(info.outputDir, { recursive: true })
  const album = await owner.album('Fünftausend')
  const files = Array.from({ length: REAL }, (_, i) => {
    const n = (i % 24) + 1
    const path = info.outputPath(`${i}.jpg`)
    copyFileSync(fixture(`${n}.thumb.jpg`), path)
    appendFileSync(path, String(i))
    return photo(n, { path, preview: fixture(`${n}.thumb.jpg`) })
  })
  await owner.upload(album, files)
  const { url } = await owner.link(album)
  for (const type of [chromium, firefox, webkit]) {
    const browser = await type.launch()
    const page = await browser.newPage({ locale: 'de-DE' })
    await page.addInitScript(repeat, [COUNT, JUNE])
    const start = Date.now()
    await page.goto(url)
    await expect(page.locator('.tile img').first()).toBeVisible({ timeout: 60_000 })
    const opened = Date.now() - start
    await expect(page.locator('.tile')).toHaveCount(COUNT)
    const frames = await page.evaluate(async () => {
      const times: number[] = []
      let last = performance.now()
      const root = document.documentElement
      const distance = root.scrollHeight - innerHeight
      const steps = 240
      for (let i = 0; i <= steps; i++) {
        scrollTo(0, (distance * i) / steps)
        await new Promise(requestAnimationFrame)
        const now = performance.now()
        times.push(Math.round(now - last))
        last = now
      }
      times.sort((a, b) => a - b)
      return { median: times[120] ?? 0, p95: times[228] ?? 0, worst: times[240] ?? 0 }
    })
    await page.evaluate(() => scrollTo(0, document.documentElement.scrollHeight))
    await expect(page.locator('.tile').last().locator('img')).toBeVisible()
    const pictures = await page.locator('.tile img').count()
    process.stdout.write(`\n${type.name()} ${JSON.stringify({ opened, frames, pictures })}\n`)
    // Only what is near the screen stays in memory.
    expect(pictures).toBeLessThan(400)
    expect(frames.p95).toBeLessThan(60)
    await browser.close()
  }
})
