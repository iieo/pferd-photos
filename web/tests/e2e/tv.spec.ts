import { AxeBuilder } from '@axe-core/playwright'

import { JUNE, expect, fixture, photo, test, video } from './owner.ts'

test.use({ viewport: { width: 1280, height: 720 } })

test('shows a code, then the album, and ends cleanly', async ({ page, owner }) => {
  const album = await owner.album('Fernsehabend', [
    photo(1, { caption: 'Am Steg' }),
    video({ path: fixture('small.mp4'), taken_at: JUNE - 200_000 }),
    photo(8),
  ])
  await page.goto('/tv')
  await expect(page).toHaveURL('/s/tv.html')
  const code = page.locator('.code')
  await expect(code).toHaveText(/^[2-9A-Z]{4} [2-9A-Z]{4}$/)
  await expect(page.getByRole('img', { name: 'QR-Code' })).toBeVisible()
  const safety = (await page.locator('.safety').textContent()) ?? ''
  expect(safety.replaceAll(' ', '')).toMatch(/^\d{20}$/)
  const { violations } = await new AxeBuilder({ page }).analyze()
  expect(violations).toEqual([])

  const shownCode = (await code.textContent())?.replace(' ', '') ?? ''
  // The app refuses an address whose safety number belongs to another key.
  const address = `${new URL(page.url()).origin}/tv#${shownCode}.${safety.replaceAll(' ', '')}`
  expect((await owner.television(address, album)).safety_code).toBe(safety)

  await expect(page.getByRole('img', { name: 'Am Steg' })).toBeVisible()
  await page.keyboard.press('ArrowRight')
  await expect(page.locator('.show video')).toBeVisible()
  await page.keyboard.press('ArrowRight')
  await expect(page.locator('.show video')).toHaveCount(0)
  await page.keyboard.press('ArrowLeft')
  await page.keyboard.press('ArrowLeft')
  await expect(page.getByRole('img', { name: 'Am Steg' })).toBeVisible()
  await page.keyboard.press('Enter')
  await expect(page.getByRole('button', { name: 'Fortsetzen' })).toBeVisible()
  expect((await new AxeBuilder({ page }).analyze()).violations).toEqual([])
  await page.keyboard.press('Enter')
  await expect(page.getByRole('button', { name: 'Anhalten' })).toBeVisible()

  await page.keyboard.press('Escape')
  await expect(page.getByRole('dialog')).toContainText('Anzeige beenden?')
  await page.keyboard.press('Escape')
  await expect(page.getByRole('dialog')).toHaveCount(0)

  await owner.stopTelevision(shownCode)
  await expect(page.getByRole('heading', { name: 'Die Verbindung ist beendet' })).toBeVisible({
    timeout: 20_000,
  })
  await expect(page.locator('.show')).toHaveCount(0)
  await expect(page.getByRole('button', { name: 'Neuen Code anzeigen' })).toBeFocused()
  await page.keyboard.press('Enter')
  await expect(code).toBeVisible()
  await expect(code).not.toHaveText(shownCode)
})

test('can be ended on the television', async ({ page, owner }) => {
  const album = await owner.album('Kurz', [photo(1)])
  await page.goto('/tv')
  const code = (await page.locator('.code').textContent()) ?? ''
  await owner.television(code, album)
  await expect(page.locator('.show img')).toBeVisible()
  await page.keyboard.press('Backspace')
  await page.keyboard.press('ArrowRight')
  await page.keyboard.press('Enter')
  await expect(page.getByRole('heading', { name: 'Die Verbindung ist beendet' })).toBeVisible()
  await expect.poll(() => owner.stopTelevision(code).then(() => 'open', () => 'over')).toBe('over')
})

test('a scanned code explains itself on a phone', async ({ page }) => {
  await page.goto(`/tv#ABCD2345.${'1'.repeat(20)}`)
  await expect(page.getByRole('heading', { name: 'Dieser Code gehört in die App' })).toBeVisible()
})
