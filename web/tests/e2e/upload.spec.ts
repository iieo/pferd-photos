import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'

import type { Page } from '@playwright/test'

import { type Owner, expect, fixture, photo, test } from './owner.ts'

const LOCATION = /gps|geheimort|location/i
const tags = (path: string) =>
  execFileSync('exiftool', ['-G1', '-a', '-s', '-ee', path], { encoding: 'utf8' })
    .split('\n')
    .filter((line) => LOCATION.test(line) && !/^\[(System|ExifTool|File)\]/.test(line))

async function open(
  page: Page,
  owner: Owner,
  options: Record<string, unknown> = {},
  through = (url: string) => url,
) {
  const album = await owner.album('Gäste', [photo(1)])
  await page.goto(through((await owner.link(album, { allow_upload: true, ...options })).url))
  await page.getByRole('button', { name: 'Fotos hinzufügen' }).click()
  return page.getByLabel('Dateien auswählen')
}

const waiting = async (owner: Owner, name: string) =>
  (await owner.inbox()).filter((item) => item.name === name)

test('photos and videos arrive without their location', async ({ page, owner }, info) => {
  expect(tags(fixture('gps.jpg')).join()).toContain('GPSLatitude')
  expect(tags(fixture('gps.mp4')).join()).toContain('Lat=48.13')
  expect(readFileSync(fixture('gps.mov')).includes('+48.1370')).toBe(true)
  for (const name of ['picture.gif', 'progressive.jpg', 'gps.png', 'gps.heic']) {
    expect(tags(fixture(name)).join()).toContain('GPSLatitude')
  }
  const names = [
    'gps.jpg',
    'progressive.jpg',
    'gps.mp4',
    'gps.mov',
    'iphone.mov',
    'gps.heic',
    'gps.png',
    'picture.gif',
  ]
  const input = await open(page, owner)
  const dialog = page.getByRole('dialog')
  await expect(dialog).toContainText('Deine Fotos erscheinen erst nach Freigabe')
  await expect(dialog).toContainText('höchstens 11 GB pro Datei')
  await expect(dialog).toContainText('passen noch 200 Dateien mit zusammen 11 GB')
  const before = (await owner.inbox()).map((item) => item.id)
  await input.setInputFiles(names.map(fixture))
  await expect(dialog.getByRole('status')).toHaveText(
    '8 Dateien hochgeladen. Sie erscheinen nach der Freigabe.',
    { timeout: 40_000 },
  )
  const items = (await owner.inbox()).filter((item) => !before.includes(item.id))
  expect(items).toHaveLength(8)
  for (const item of items) {
    if (!/png|gif/.test(item.name)) expect(item.taken_at).toBe(Date.UTC(2026, 5, 14, 9, 42))
    const target = info.outputPath(item.name)
    const { has_thumbnail: hasThumbnail } = await owner.accept(item.id, target)
    // Not every browser understands these. The app of the owner makes the thumbnail then.
    if (!['gps.heic', 'iphone.mov'].includes(item.name)) expect(hasThumbnail).toBe(true)
    const [sent, original] = [readFileSync(target), readFileSync(fixture(item.name))]
    expect(sent.length).toBe(original.length)
    expect(sent.equals(original)).toBe(false)
    expect(sent.includes('+48.1370')).toBe(false)
    expect(tags(target).filter((line) => /\d/.test(line.split(':')[1] ?? ''))).toEqual([])
    expect(sent.includes('Geheimort')).toBe(false)
    if (hasThumbnail) expect(tags(`${target}.thumbnail`)).toEqual([])
  }
})

test('refuses what it cannot make safe, and explains it', async ({ page, owner }) => {
  const input = await open(page, owner)
  await input.setInputFiles([
    {
      name: 'halb.jpg',
      mimeType: 'image/jpeg',
      buffer: readFileSync(fixture('gps.jpg')).subarray(0, 9000),
    },
    { name: 'film.webm', mimeType: 'video/webm', buffer: readFileSync(fixture('small.webm')) },
    { name: 'seite.jpg', mimeType: 'image/jpeg', buffer: Buffer.from('<script>alert(1)</script>') },
    { name: 'leer.jpg', mimeType: 'image/jpeg', buffer: Buffer.alloc(0) },
  ])
  const rows = page.getByRole('dialog').getByRole('listitem')
  await expect(rows.nth(0)).toContainText(/nicht sicher ausschließen|ist beschädigt/)
  for (const index of [1, 2]) {
    await expect(rows.nth(index)).toContainText('Aufnahmeort nicht sicher entfernen')
  }
  await expect(rows.nth(3)).toContainText('Die Datei ist leer')
  await expect(page.getByRole('button', { name: 'Fotos hinzufügen', includeHidden: true })).toBeAttached()
})

test('continues after the connection was lost', async ({ page, owner, network }) => {
  network.broken = /\/uploads\/[^/]+\/parts\/1$/
  const input = await open(page, owner, {}, network.through)
  const before = (await waiting(owner, 'large.jpg')).length
  let firstParts = 0
  page.on('request', (request) => {
    if (request.url().endsWith('/parts/0')) firstParts++
  })
  await input.setInputFiles(fixture('large.jpg'))
  const row = page.getByRole('dialog').getByRole('listitem')
  await expect(row).toContainText('Keine Verbindung', { timeout: 40_000 })
  expect(network.dropped).toBeGreaterThan(0)
  network.broken = null
  await row.getByRole('button', { name: 'Jetzt fortsetzen' }).click()
  await expect(row).toContainText('wartet auf Freigabe', { timeout: 40_000 })
  // The original, the thumbnail and the preview: nothing was started again.
  expect(firstParts).toBe(3)
  expect(await waiting(owner, 'large.jpg')).toHaveLength(before + 1)
})

test('can be cancelled and tried again', async ({ page, owner }) => {
  await page.route('**/v1/public/uploads', async (route) => {
    await new Promise((resolve) => setTimeout(resolve, 1500))
    await route.continue().catch(() => {})
  })
  const input = await open(page, owner)
  await input.setInputFiles([fixture('5.jpg'), fixture('6.jpg')])
  const rows = page.getByRole('dialog').getByRole('listitem')
  await page.getByRole('button', { name: '5.jpg abbrechen' }).click()
  await expect(rows.nth(0)).toContainText('Abgebrochen')
  await page.unroute('**/v1/public/uploads')
  await expect(rows.nth(1)).toContainText('wartet auf Freigabe')
  expect(await waiting(owner, '5.jpg')).toHaveLength(0)
  await page.getByRole('button', { name: '5.jpg noch einmal hochladen' }).click()
  await expect(rows.nth(0)).toContainText('wartet auf Freigabe')
})

test('stops at the limit of the link', async ({ page, owner }) => {
  const input = await open(page, owner, { upload_limit: 1 })
  const dialog = page.getByRole('dialog')
  await expect(dialog).toContainText('passt noch 1 Datei')
  await input.setInputFiles([fixture('3.jpg'), fixture('4.jpg')])
  const rows = page.getByRole('dialog').getByRole('listitem')
  await expect(rows.nth(0)).toContainText('wartet auf Freigabe')
  await expect(rows.nth(1)).toContainText('die Grenze ist erreicht')
  await expect(page.locator('#upload-input')).toBeDisabled()
  await expect(dialog.getByText('passt noch')).toHaveCount(0)
})

test('is not offered if the owner does not want it', async ({ page, owner }) => {
  await page.goto((await owner.link(await owner.album('Nur ansehen', [photo(1)]))).url)
  await expect(page.getByRole('button', { name: 'Alle sichern' })).toBeVisible()
  await expect(page.getByRole('button', { name: 'Fotos hinzufügen' })).toHaveCount(0)
})

const uploadPaths = (log: string[], method: string) =>
  log.filter((line) => new RegExp(`^${method} /v1/public/uploads/[0-9a-f]+$`).test(line))

test('cancelling deletes from the server what was already sent', async ({
  page,
  owner,
  network,
}) => {
  const spaces: unknown[] = []
  network.rewrite = (path, body) => {
    if (path.endsWith('/open')) spaces.push(body['upload'])
  }
  const input = await open(page, owner, {}, network.through)
  // The first part arrives, the second one never does.
  network.broken = /\/parts\/1$/
  await input.setInputFiles(fixture('large.jpg'))
  const row = page.getByRole('dialog').getByRole('listitem')
  await expect(row).toContainText('Keine Verbindung')
  await page.getByRole('button', { name: 'large.jpg abbrechen' }).click()
  await expect(row).toContainText('Abgebrochen')
  await expect.poll(() => uploadPaths(network.log, 'DELETE')).toHaveLength(1)
  network.broken = null
  // The whole space of the link is free again.
  await page.reload()
  await expect(page.getByRole('button', { name: 'Fotos hinzufügen' })).toBeVisible()
  expect(spaces).toHaveLength(2)
  expect(spaces[1]).toEqual(spaces[0])
  expect(await waiting(owner, 'large.jpg')).toHaveLength(0)
})

test('waits when the server asks for it', async ({ page, owner, network }) => {
  const input = await open(page, owner, {}, network.through)
  const refusals = [
    { status: 408, error: { code: 'unavailable' } },
    { status: 503, headers: { 'retry-after': '1' }, error: { code: 'unavailable' } },
    {
      status: 429,
      headers: { 'retry-after': '7' },
      error: { code: 'rate_limited', scope: 'address' },
    },
  ]
  network.refuse = (path) => (path.endsWith('/parts/0') ? (refusals.shift() ?? null) : null)
  await input.setInputFiles(fixture('5.jpg'))
  const row = page.getByRole('dialog').getByRole('listitem')
  await expect(row).toContainText(/Zu viele Anfragen\. Geht um \d+:\d\d von selbst weiter\./)
  await expect(row).toContainText('wartet auf Freigabe')
  expect(refusals).toEqual([])
})
