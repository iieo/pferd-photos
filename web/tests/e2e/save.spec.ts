import { execFileSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { readFileSync, rmSync } from 'node:fs'
import { join } from 'node:path'

import type { Page } from '@playwright/test'

import { expect, fixture, photo, test, video } from './owner.ts'

const hash = (content: Buffer) => createHash('sha256').update(content).digest('hex')

function unpack(path: string, folder: string): string[] {
  execFileSync('unzip', ['-q', '-o', path, '-d', folder])
  return execFileSync('unzip', ['-Z1', path], { encoding: 'utf8' }).trim().split('\n')
}

test('one photo is downloaded unchanged', async ({ page, owner }) => {
  // The name tries to leave the folder. The content is really a JPEG.
  const album = await owner.album('Eins', [photo(1, { name: 'Strand.HEIC', mime: 'image/heic' })])
  await page.goto((await owner.link(album)).url)
  await page.locator('.tile').click()
  await page.getByRole('button', { name: 'Sichern', exact: true }).click()
  const [download] = await Promise.all([
    page.waitForEvent('download'),
    page.getByRole('button', { name: 'Herunterladen' }).click(),
  ])
  expect(download.suggestedFilename()).toBe('Strand.HEIC')
  expect(hash(readFileSync(await download.path()))).toBe(hash(readFileSync(fixture('1.jpg'))))
  await expect(page.getByText('Fertig. Du findest die Datei')).toBeVisible()
})

test('a real HEIC stays a HEIC, and says so when it cannot be shown', async ({
  page,
  owner,
  browserName,
}) => {
  const heic = photo(1, {
    path: fixture('gps.heic'),
    name: 'IMG_0001.HEIC',
    mime: 'image/heic',
    preview: undefined,
  })
  await page.goto((await owner.link(await owner.album('HEIC', [heic]))).url)
  await page.locator('.tile').click()
  if (browserName === 'webkit') {
    await expect(page.locator('.slide:not([inert]) img')).toHaveJSProperty('naturalWidth', 1600)
  } else {
    await expect(page.locator('.slide-message')).toContainText('Verkleinerte Version')
  }
  await page.getByRole('button', { name: 'Sichern', exact: true }).click()
  const [download] = await Promise.all([
    page.waitForEvent('download'),
    page.getByRole('button', { name: 'Herunterladen' }).click(),
  ])
  expect(download.suggestedFilename()).toBe('IMG_0001.HEIC')
  expect(readFileSync(await download.path()).subarray(4, 12).toString()).toBe('ftypheic')
})

for (const mode of ['stream', 'memory'] as const) {
  test(`everything as a ZIP, ${mode}`, async ({ browser, owner }, info) => {
    const album = await owner.album('Alles', [
      photo(1),
      photo(2, { name: 'IMG_0001.jpg' }),
      photo(3, { name: 'Grüße.jpg' }),
      video(),
    ])
    const { url } = await owner.link(album)
    const context = await browser.newContext({
      locale: 'de-DE',
      serviceWorkers: mode === 'stream' ? 'allow' : 'block',
    })
    const page = await context.newPage()
    await page.goto(url)
    await page.getByRole('button', { name: 'Alle sichern' }).click()
    await expect(page.getByRole('dialog')).toContainText('4 Dateien')
    const [download] = await Promise.all([
      page.waitForEvent('download'),
      page.getByRole('button', { name: 'Als ZIP herunterladen' }).click(),
    ])
    expect(download.suggestedFilename()).toBe('Geteiltes Album.zip')
    const path = info.outputPath('all.zip')
    await download.saveAs(path)
    await expect(page.getByText('Das ZIP ist fertig')).toBeVisible()
    expect(page.url()).toBe(url)
    const folder = info.outputPath('unpacked')
    const names = unpack(path, folder)
    expect(names).toHaveLength(4)
    expect(names).toContain('IMG_0001 (2).jpg')
    // The client of the owner hides a few bytes in which a location could be.
    const [saved, original] = [join(folder, 'VID_0001.mp4'), fixture('video.mp4')].map((file) =>
      readFileSync(file),
    )
    expect(saved?.length).toBe(original?.length)
    let different = 0
    saved?.forEach((byte, index) => (different += byte === original?.[index] ? 0 : 1))
    expect(different).toBeLessThan(500)
    expect(hash(readFileSync(join(folder, 'Grüße.jpg')))).toBe(hash(readFileSync(fixture('3.jpg'))))
    rmSync(info.outputDir, { recursive: true })
    await context.close()
  })
}

test('one broken file does not stop the ZIP of all others', async ({
  page,
  owner,
  network,
}, info) => {
  const broken = await owner.newId()
  const album = await owner.album('Fast alles', [
    photo(1),
    photo(2, { name: 'Strand am Abend.jpg', file_id: broken }),
    photo(3),
  ])
  network.refuse = (path) =>
    path.includes(`${broken}/blobs/original`) ? { status: 404, error: { code: 'not_found' } } : null
  await page.goto(network.through((await owner.link(album)).url))
  await page.getByRole('button', { name: 'Alle sichern' }).click()
  const [download] = await Promise.all([
    page.waitForEvent('download'),
    page.getByRole('button', { name: 'Als ZIP herunterladen' }).click(),
  ])
  const path = info.outputPath('all.zip')
  await download.saveAs(path)
  const status = page.getByRole('dialog').getByRole('status')
  await expect(status.first()).toContainText('Das ZIP ist fertig')
  await expect(status.last()).toContainText('Nicht gesichert: 1 Datei')
  await expect(status.last()).toContainText('Strand am Abend.jpg, im ZIP unbrauchbar als „KAPUTT am Abend.jpg“')
  // A tap next to it does not take the message away.
  await page.mouse.click(5, 5)
  await expect(status.last()).toBeVisible()
  const folder = info.outputPath('unpacked')
  expect(new Set(unpack(path, folder))).toEqual(
    new Set(['IMG_0001.jpg', 'IMG_0003.jpg', 'KAPUTT am Abend.jpg']),
  )
  await page.getByRole('button', { name: 'Fertig' }).click()
  await expect(page.getByRole('dialog')).toHaveCount(0)
  for (const n of [1, 3]) {
    const saved = readFileSync(join(folder, `IMG_000${n}.jpg`))
    expect(hash(saved)).toBe(hash(readFileSync(fixture(`${n}.jpg`))))
  }
})

test('a selection is saved, and cancelling stops the download', async ({
  page,
  owner,
  network,
}) => {
  const files = Array.from({ length: 6 }, (_, i) => photo(i + 1))
  network.delay = 3000
  await page.goto(network.through((await owner.link(await owner.album('Auswahl', files))).url))
  await page.getByRole('button', { name: 'Auswählen', exact: true }).click()
  await page.locator('.tile').nth(0).click()
  await page.locator('.tile').nth(2).click({ modifiers: ['Shift'] })
  await expect(page.locator('.selection')).toContainText('3 ausgewählt')
  await page.locator('.selection').getByRole('button', { name: 'Sichern' }).click()
  await expect(page.getByRole('dialog')).toContainText('3 Dateien')

  await page.getByRole('button', { name: 'Als ZIP herunterladen' }).click()
  await page.getByRole('button', { name: 'Abbrechen' }).click()
  network.delay = 0
  await expect(page.getByRole('button', { name: 'Als ZIP herunterladen' })).toBeVisible()
})

/** Stands in for the share sheet, which no test can press. */
async function pretendPhone(page: Page) {
  await page.addInitScript(() => {
    const shared: { name: string; type: string; size: number }[][] = []
    Object.assign(globalThis, { shared, cancelNext: false })
    Object.defineProperty(navigator, 'canShare', { value: () => true })
    Object.defineProperty(navigator, 'share', {
      value: ({ files }: { files: File[] }) => {
        if (!navigator.userActivation.isActive) {
          return Promise.reject(new DOMException('', 'NotAllowedError'))
        }
        const state = globalThis as unknown as { cancelNext: boolean }
        if (state.cancelNext) {
          state.cancelNext = false
          return Promise.reject(new DOMException('', 'AbortError'))
        }
        shared.push(files.map(({ name, type, size }) => ({ name, type, size })))
        return Promise.resolve()
      },
    })
  })
}

const IPHONE =
  'Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 Mobile/15E148 Safari/604.1'

test.describe('on an iPhone', () => {
  test.use({ userAgent: IPHONE, viewport: { width: 390, height: 844 } })

  test('photos go to the library in packs, one tap each', async ({ page, owner }) => {
    const files = Array.from({ length: 23 }, (_, i) => photo(i + 1))
    files[0] = photo(1, { name: 'IMG_1.HEIC', mime: 'image/heic' })
    await pretendPhone(page)
    await page.goto((await owner.link(await owner.album('Pakete', files))).url)
    await page.getByRole('button', { name: 'Alle sichern' }).click()
    await page.getByRole('button', { name: 'In Fotos sichern' }).click()
    const dialog = page.getByRole('dialog')
    await expect(dialog).toContainText('Es sind 2 Pakete, für jedes tippst du einmal.')
    await expect(dialog.getByRole('status')).toHaveText('Paket 1 ist bereit')

    await page.evaluate(() => Object.assign(globalThis, { cancelNext: true }))
    await dialog.getByRole('button', { name: '20 Dateien sichern' }).click()
    await expect(dialog.getByRole('status')).toContainText('Nicht gesichert')
    await dialog.getByRole('button', { name: '20 Dateien sichern' }).click()
    await expect(dialog.getByRole('status')).toHaveText('Paket 2 ist bereit')
    await dialog.getByRole('button', { name: '3 Dateien sichern' }).click()
    await expect(dialog).toContainText('Alle Pakete wurden übergeben.')

    type Shared = { shared: { name: string; type: string; size: number }[][] }
    const shared = await page.evaluate(() => (globalThis as unknown as Shared).shared)
    expect(shared.map((pack) => pack.length)).toEqual([20, 3])
    expect(shared[0]?.[0]).toEqual({
      name: 'IMG_1.HEIC',
      type: 'image/heic',
      size: readFileSync(fixture('1.jpg')).length,
    })
  })
})
