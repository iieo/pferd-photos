/** Pictures for looking at the page by hand. Only runs with PHOTOS_SCREENSHOTS=<folder>. */
import type { Page } from '@playwright/test'

import { JUNE, expect, fixture, photo, test, video } from './owner.ts'

const folder = process.env['PHOTOS_SCREENSHOTS']
test.skip(!folder, 'only on request')
test.skip(({ browserName }) => browserName !== 'chromium', 'one browser is enough')

const screens = [
  [320, 640],
  [768, 1024],
  [1280, 800],
] as const

for (const colorScheme of ['light', 'dark'] as const) {
  for (const [width, height] of screens) {
    test(`${width} ${colorScheme}`, async ({ page, owner, network }) => {
      await page.setViewportSize({ width, height })
      await page.emulateMedia({ colorScheme, reducedMotion: 'reduce' })
      const shot = async (name: string, target: Page = page) => {
        await target.waitForTimeout(300)
        await target.screenshot({ path: `${folder}/${width}-${colorScheme}-${name}.png` })
      }
      const files = Array.from({ length: 24 }, (_, i) =>
        photo(i + 1, i === 0 ? { caption: 'Der Steg am frühen Morgen', camera: 'Testcam 5' } : {}),
      )
      files.push(video({ path: fixture('small.mp4'), taken_at: JUNE }))
      const album = await owner.album('Sommer am See', files)
      const link = await owner.link(album, { password: 'abc', allow_upload: true })
      await page.goto(link.url)
      const field = page.getByLabel('Passwort', { exact: true })
      await field.fill('falsch')
      await page.keyboard.press('Enter')
      await expect(page.getByRole('alert')).toContainText('stimmt nicht')
      await shot('1-passwort')
      await field.fill('abc')
      await page.keyboard.press('Enter')
      await expect(page.locator('.tile img').nth(10)).toBeVisible()
      await shot('2-album')
      await page.getByRole('button', { name: 'Sonntag, 14. Juni auswählen' }).click()
      await shot('3-auswahl')
      await page.getByRole('button', { name: 'Fertig' }).click()
      await page.getByRole('button', { name: 'Alle sichern' }).click()
      await shot('4-sichern')
      await page.getByRole('button', { name: 'Schließen' }).click()
      await page.getByRole('button', { name: 'Fotos hinzufügen' }).click()
      await page
        .getByLabel('Dateien auswählen')
        .setInputFiles(['gps.jpg', 'large.jpg', 'small.webm'].map(fixture))
      await expect(page.getByText('Aufnahmeort nicht sicher')).toBeVisible({ timeout: 30_000 })
      await shot('5-hochladen')
      await page.getByRole('button', { name: 'Schließen' }).click()
      await page.locator('.tile').nth(1).click()
      await expect(page.locator('.slide:not([inert]):not([aria-busy]) img')).toBeVisible()
      await shot('6-foto')
      await page.getByRole('button', { name: /Informationen anzeigen$/ }).click()
      await shot('7-infos')
      await page.keyboard.press('ArrowLeft')
      await expect(page.locator('.viewer video')).toBeVisible()
      await shot('8-video')
      network.rewrite = (path, body) => {
        if (path.endsWith('/open')) body['owner_public_identity'] = 'AAAA'
      }
      const open = await owner.link(album)
      await page.goto(network.through(open.url))
      await expect(page.getByRole('heading', { name: 'Der Link passt nicht' })).toBeVisible()
      await shot('10-falsche-person')
      await owner.deleteLink(link.id)
      await page.goto('about:blank')
      await page.goto(link.url)
      await expect(page.getByRole('heading', { name: 'Diesen Link gibt es nicht mehr' })).toBeVisible()
      await shot('9-beendet')
      if (width === 320) return
      await page.goto('/tv')
      const code = page.locator('.code')
      await expect(code).toBeVisible()
      await shot('tv-1-code')
      await owner.television((await code.textContent()) ?? '', album)
      await expect(page.locator('.show img, .show video').first()).toBeVisible()
      await page.keyboard.press('ArrowRight')
      await page.waitForTimeout(1200)
      await shot('tv-2-bild')
      await page.keyboard.press('Escape')
      await shot('tv-3-beenden')
    })
  }
}

test('size of the first visit', async ({ page, owner }) => {
  const { url } = await owner.link(await owner.album('Größe', [photo(1)]))
  const sizes: Promise<[string, number]>[] = []
  page.on('requestfinished', (request) => {
    const size = request.sizes().then(({ responseBodySize, responseHeadersSize }) => {
      const name = new URL(request.url()).pathname.replace(/[\w-]{20,}/g, '…')
      return [name, responseBodySize + responseHeadersSize] satisfies [string, number]
    })
    sizes.push(size)
  })
  await page.goto(url)
  await expect(page.locator('.tile img')).toBeVisible()
  await page.waitForTimeout(2000)
  const all = await Promise.all(sizes)
  const total = all.reduce((sum, [, size]) => sum + size, 0)
  process.stdout.write(`${all.map((entry) => entry.join(' ')).join('\n')}\ntotal ${total}\n`)
})
