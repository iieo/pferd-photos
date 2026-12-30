import { AxeBuilder } from '@axe-core/playwright'

import { JUNE, expect, photo, test, video } from './owner.ts'

const secretOf = (url: string) => new URL(url).hash.slice(1)

test('shows an album without a password, and the secret never leaves the page', async ({
  page,
  context,
  owner,
}) => {
  const album = await owner.album('Sommer am See', [
    photo(1, { caption: 'Steg <b>am</b> Morgen', camera: 'Testcam 5' }),
    photo(2),
    photo(7),
    video({ taken_at: JUNE - 1000 }),
  ])
  const { url } = await owner.link(album)
  const secret = secretOf(url)
  const sent: string[] = []
  context.on('request', (request) => {
    sent.push(
      JSON.stringify([request.url(), request.headers(), request.postData() ?? '']).toLowerCase(),
    )
  })
  await page.goto(url)
  await expect(page.getByRole('heading', { name: 'Sommer am See' })).toBeVisible()
  await expect(page.getByText('3 Fotos und 1 Video')).toBeVisible()
  await expect(page.getByRole('heading', { name: 'Sonntag, 14. Juni' })).toBeVisible()
  await expect(page.getByRole('heading', { name: 'Samstag, 13. Juni' })).toBeVisible()
  await expect(page.locator('.tile img')).toHaveCount(4)

  await page.getByRole('button', { name: /^Foto, 14\. Juni 2026, 11:41/ }).click()
  const viewer = page.getByRole('dialog')
  await expect(viewer.getByRole('img', { name: 'Steg <b>am</b> Morgen' })).toBeVisible()
  const title = viewer.locator('.viewer-title')
  await expect(title).toHaveAccessibleName('14. Juni 2026 11:41 Informationen anzeigen')
  await expect(title.getByText('11:41')).toBeVisible()
  await title.click()
  await expect(title).toHaveAccessibleName('14. Juni 2026 11:41 Informationen ausblenden')
  await expect(viewer.getByText('Aufgenommen')).toHaveCount(0)
  await expect(viewer.getByRole('region', { name: 'Infos' })).toContainText('Testcam 5')
  await expect(viewer.getByText('Steg <b>am</b> Morgen')).toBeVisible()
  await expect(page.locator('html')).not.toContainText(/Geheimort|48[.,]13|11[.,]57/)
  await page.keyboard.press('ArrowLeft')
  await expect(viewer.locator('video')).toBeVisible()

  expect(sent.length).toBeGreaterThan(10)
  expect(sent.filter((request) => request.includes(secret.toLowerCase()))).toEqual([])
  const stored = await page.evaluate(async () => [
    ...Object.values(localStorage),
    ...Object.values(sessionStorage),
    ...(await caches.keys()),
    ...(await indexedDB.databases()).map(({ name }) => name),
    document.cookie,
  ])
  expect(stored).toEqual([''])
})

test('asks for the password and says when it is wrong', async ({ page, owner }) => {
  const album = await owner.album('Mit Passwort', [photo(3)])
  const { url } = await owner.link(album, { password: 'Geheim 42' })
  await page.goto(url)
  const field = page.getByLabel('Passwort', { exact: true })
  await expect(field).toBeFocused()
  await page.getByRole('button', { name: 'Öffnen' }).click()
  await expect(page.getByRole('alert')).toHaveText('Gib das Passwort ein.')
  await field.fill('geheim 42')
  await page.keyboard.press('Enter')
  await expect(page.getByRole('alert')).toContainText('Das Passwort stimmt nicht')
  await expect(field).toBeFocused()
  await expect(field).toHaveAttribute('aria-invalid', 'true')
  await page.getByLabel('Passwort anzeigen').check()
  await expect(field).toHaveAttribute('type', 'text')
  await field.fill('Geheim 42')
  await page.keyboard.press('Enter')
  await expect(page.getByRole('heading', { name: 'Mit Passwort' })).toBeVisible()
  await expect(page.locator('.tile img')).toHaveCount(1)
})

test('explains links that do not work', async ({ page, owner }) => {
  const album = await owner.album('Abgelaufen', [photo(4)])
  const gone = page.getByRole('heading', { name: 'Diesen Link gibt es nicht mehr' })
  const incomplete = page.getByRole('heading', { name: 'Der Link ist unvollständig' })

  const revoked = await owner.link(album)
  await owner.deleteLink(revoked.id)
  await page.goto(revoked.url)
  await expect(gone).toBeVisible()

  const expired = await owner.link(album, { expires_at: Date.now() + 1500 })
  await page.waitForTimeout(2000)
  await page.goto('about:blank')
  await page.goto(expired.url)
  await expect(gone).toBeVisible()

  const { url } = await owner.link(album)
  await page.goto('about:blank')
  await page.goto(url.split('#')[0] ?? '')
  await expect(incomplete).toBeVisible()

  // A secret that has the right form but is not the one of this link.
  await page.goto('about:blank')
  await page.goto(`${url.split('#')[0]}#${'A'.repeat(43)}`)
  await expect(incomplete).toBeVisible()
})

test('offers another attempt without a connection', async ({ page, owner }) => {
  const album = await owner.album('Funkloch', [photo(5)])
  const { url } = await owner.link(album)
  await page.route('**/v1/public/**', (route) => route.abort())
  await page.goto(url)
  await expect(page.getByRole('heading', { name: 'Keine Verbindung' })).toBeVisible()
  await page.unroute('**/v1/public/**')
  await page.getByRole('button', { name: 'Noch einmal versuchen' }).click()
  await expect(page.getByRole('heading', { name: 'Funkloch' })).toBeVisible()
})

test('says so when an album is empty', async ({ page, owner }) => {
  const { url } = await owner.link(await owner.album('Leer'))
  await page.goto(url)
  await expect(page.getByRole('heading', { name: 'Leer', exact: true })).toBeVisible()
  await expect(page.getByRole('heading', { name: 'Noch keine Fotos' })).toBeVisible()
  await expect(page.getByRole('button')).toHaveCount(0)
})

test('continues when the session has ended, and says when the link is over', async ({
  page,
  owner,
  network,
}) => {
  const album = await owner.album('Lange offen', [photo(6), photo(8)])
  const link = await owner.link(album)
  let isExpired = true
  network.refuse = (path) => {
    if (!isExpired || !path.startsWith('/v1/public/files/')) return null
    isExpired = false
    return { status: 401, error: { code: 'unauthorized' } }
  }
  await page.goto(network.through(link.url))
  await expect(page.locator('.tile img')).toHaveCount(2)
  expect(network.log.filter((line) => line.endsWith('/open'))).toHaveLength(2)

  await owner.deleteLink(link.id)
  await page.getByRole('button', { name: 'Alle sichern' }).click()
  await page.getByRole('button', { name: 'Als ZIP herunterladen' }).click()
  await expect(page.getByRole('dialog').getByRole('status')).toContainText('gilt nicht mehr')
})

test('works with the keyboard alone', async ({ page, owner, browserName }) => {
  const files = Array.from({ length: 14 }, (_, i) => photo(i + 1))
  const { url } = await owner.link(await owner.album('Tastatur', files))
  await page.setViewportSize({ width: 768, height: 900 })
  await page.goto(url)
  await expect(page.locator('.tile')).toHaveCount(14)
  // Safari only reaches buttons with the Option key, unless a setting is changed.
  const tab = browserName === 'webkit' ? 'Alt+Tab' : 'Tab'
  for (let i = 0; i < 4; i++) await page.keyboard.press(tab)
  const tile = (n: number) => page.locator('.tile').nth(n)
  await expect(tile(0)).toBeFocused()
  await page.keyboard.press('ArrowRight')
  await expect(tile(1)).toBeFocused()
  // The first day has five photos in one row, the next one starts below.
  await page.keyboard.press('ArrowDown')
  await expect(tile(6)).toBeFocused()
  await page.keyboard.press('End')
  await expect(tile(13)).toBeFocused()
  await page.keyboard.press('Enter')
  const viewer = page.getByRole('dialog')
  await expect(viewer).toHaveAttribute('aria-label', '14 von 14')
  await page.keyboard.press('ArrowLeft')
  await expect(viewer).toHaveAttribute('aria-label', '13 von 14')
  await page.keyboard.press('i')
  await expect(viewer.getByRole('region', { name: 'Infos' })).toBeVisible()
  await page.keyboard.press('+')
  await expect(viewer.getByRole('button', { name: 'Verkleinern' })).toBeVisible()
  await page.keyboard.press('0')
  await expect(viewer.getByRole('button', { name: 'Vergrößern' })).toBeVisible()
  await page.keyboard.press('Escape')
  await expect(viewer).toHaveCount(0)
  await expect(tile(12)).toBeFocused()

  await page.getByRole('button', { name: 'Auswählen', exact: true }).press('Enter')
  await expect(tile(12)).toBeFocused()
  await page.keyboard.press('Space')
  await expect(tile(12)).toHaveAttribute('aria-pressed', 'true')
  await expect(page.locator('.selection')).toContainText('1 ausgewählt')
  await page.getByRole('button', { name: 'Sonntag, 14. Juni auswählen' }).press('Enter')
  await expect(page.locator('.selection')).toContainText('6 ausgewählt')
  await page.keyboard.press('Escape')
  await expect(page.locator('.selection')).toBeHidden()
})

test('the back button closes a photo', async ({ page, owner }) => {
  const { url } = await owner.link(await owner.album('Zurück', [photo(1), photo(2)]))
  await page.goto(url)
  await page.locator('.tile').first().click()
  await expect(page.getByRole('dialog')).toBeVisible()
  await page.goBack()
  await expect(page.getByRole('dialog')).toHaveCount(0)
  await expect(page.getByRole('heading', { name: 'Zurück' })).toBeVisible()
  expect(page.url()).toBe(url)
})

test('swiping and zooming with a finger', async ({ page, owner }) => {
  const { url } = await owner.link(await owner.album('Wischen', [photo(1), photo(2)]))
  await page.goto(url)
  await page.locator('.tile').first().click()
  const viewer = page.getByRole('dialog')
  await expect(viewer.locator('.slide:not([inert]) img')).toBeVisible()
  // The same events as from a finger, all three browsers can be driven that way.
  const swipe = (dx: number, dy: number) =>
    page.locator('.stage').evaluate(
      (stage, [x, y]) => {
        const at = (type: string, share: number) =>
          stage.dispatchEvent(
            new PointerEvent(type, {
              pointerId: 1,
              pointerType: 'mouse',
              button: 0,
              bubbles: true,
              clientX: 500 + (x ?? 0) * share,
              clientY: 300 + (y ?? 0) * share,
            }),
          )
        stage.setPointerCapture = () => {}
        at('pointerdown', 0)
        at('pointermove', 0.5)
        at('pointermove', 1)
        at('pointerup', 1)
      },
      [dx, dy],
    )
  await swipe(-600, 10)
  await expect(viewer).toHaveAttribute('aria-label', '2 von 2')
  await swipe(-600, 10)
  await expect(viewer).toHaveAttribute('aria-label', '2 von 2')
  await swipe(5, -200)
  await expect(viewer.getByRole('region', { name: 'Infos' })).toBeVisible()
  await swipe(5, 200)
  await expect(viewer.getByRole('region', { name: 'Infos' })).toBeHidden()
  await swipe(5, 200)
  await expect(viewer).toHaveCount(0)
})

test('footer only shows what the server has set', async ({ page, owner }) => {
  const { url } = await owner.link(await owner.album('Fuß'))
  await page.goto(url)
  const footer = page.getByRole('contentinfo')
  await expect(footer.getByRole('link', { name: 'Quellcode' })).toHaveAttribute(
    'href',
    'https://example.org/source',
  )
  await expect(footer.getByRole('link', { name: 'Impressum' })).toBeVisible()
  await expect(footer.getByRole('link', { name: 'Datenschutz' })).toHaveCount(0)
  const licenses = await page.request.get('/s/licenses.txt')
  expect(await licenses.text()).toContain('AGPL-3.0-only')
})

test('speaks English', async ({ browser, owner }) => {
  const { url } = await owner.link(await owner.album('Holiday', [photo(1)]))
  const page = await browser.newPage({ locale: 'en-GB' })
  await page.goto(url)
  await expect(page.getByRole('button', { name: 'Save all' })).toBeVisible()
  await expect(page.getByRole('heading', { name: 'Sunday 14 June' })).toBeVisible()
  await expect(page.locator('html')).toHaveAttribute('lang', 'en')
  await page.close()
})

for (const colorScheme of ['light', 'dark'] as const) {
  test(`axe finds nothing, ${colorScheme}`, async ({ page, owner }) => {
    const album = await owner.album('Barrierefrei', [photo(1), photo(2), photo(9), video()])
    const { url } = await owner.link(album, { password: 'abc', allow_upload: true })
    await page.emulateMedia({ colorScheme, reducedMotion: 'reduce' })
    const check = async () => {
      const { violations } = await new AxeBuilder({ page }).analyze()
      expect(violations.map(({ id, nodes }) => [id, nodes.map(({ html }) => html)])).toEqual([])
    }
    await page.goto(url)
    const field = page.getByLabel('Passwort', { exact: true })
    await field.fill('falsch')
    await page.keyboard.press('Enter')
    await expect(page.getByRole('alert')).toContainText('stimmt nicht')
    await check()
    await field.fill('abc')
    await page.keyboard.press('Enter')
    await expect(page.locator('.tile img')).toHaveCount(4)
    await check()
    await page.getByRole('button', { name: 'Auswählen', exact: true }).click()
    await page.locator('.tile').first().click()
    await check()
    await page.getByRole('button', { name: 'Fertig' }).click()
    await page.getByRole('button', { name: 'Alle sichern' }).click()
    await check()
    await page.getByRole('button', { name: 'Schließen' }).click()
    await page.getByRole('button', { name: 'Fotos hinzufügen' }).click()
    await check()
    await page.getByRole('button', { name: 'Schließen' }).click()
    await page.locator('.tile').nth(2).click()
    await page.getByRole('button', { name: /Informationen anzeigen$/ }).click()
    await expect(page.getByRole('region', { name: 'Infos' })).toBeVisible()
    await check()
  })
}
