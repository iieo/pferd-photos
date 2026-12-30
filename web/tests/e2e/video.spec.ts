import { expect, fixture, photo, test, video } from './owner.ts'

/** As an iPhone writes it. */
const mov = { path: fixture('video.mov'), name: 'IMG_0001.MOV', mime: 'video/quicktime' }

for (const [format, change] of [
  ['MP4', { path: fixture('stream.mp4') }],
  ['MOV', { ...mov, path: fixture('stream.mov') }],
  ['MP4 with its index at the end', { path: fixture('late.mp4') }],
] as const) {
  test(`${format} starts and jumps fast with 10 Mbit/s`, async ({ page, owner, network }) => {
    network.rate = 1.25e6
    const { url } = await owner.link(await owner.album('Video', [video(change)]))
    await page.goto(network.through(url))
    await page.locator('.tile').click()
    const player = page.locator('.viewer video')
    await player.waitFor({ state: 'attached' })
    /** Milliseconds until there is a picture at this time. */
    const wait = (time: number) =>
      player.evaluate(async (element: HTMLVideoElement, target) => {
        const start = performance.now()
        if (target > 0) {
          element.pause()
          element.currentTime = target
        }
        while (element.seeking || element.readyState < 2) {
          await new Promise((resolve) => setTimeout(resolve, 20))
        }
        return performance.now() - start
      }, time)
    expect(await wait(0)).toBeLessThan(3000)
    const source = await player.evaluate((element: HTMLVideoElement) => element.currentSrc)
    expect(source).toContain('/s/stream/')
    expect(await player.evaluate((element: HTMLVideoElement) => element.duration)).toBeCloseTo(40, 0)

    for (const time of [35, 12, 28]) {
      const before = network.received
      expect(await wait(time)).toBeLessThan(3000)
      // Only what is there, and not everything on the way.
      expect(network.received - before).toBeLessThan(4e6)
    }
    // The picture at this point really is another one than at the start.
    const color = await player.evaluate((element: HTMLVideoElement) => {
      const canvas = document.createElement('canvas')
      canvas.width = canvas.height = 32
      const context = canvas.getContext('2d')
      context?.drawImage(element, 0, 0, 32, 32)
      return [...(context?.getImageData(0, 0, 32, 32).data ?? [])].filter(Boolean).length
    })
    expect(color).toBeGreaterThan(1500)
    // Nothing new is loaded after the photo was closed. Firefox still finishes what is on the way.
    await page.keyboard.press('Escape')
    await expect(page.locator('video')).toHaveCount(0)
    await page.waitForTimeout(1000)
    const before = network.received
    await page.waitForTimeout(1500)
    expect(network.received).toBe(before)
  })
}

for (const [small, width] of [
  ['small.mp4', 320],
  ['odd.mp4', 1280],
] as const) {
  test(`plays the small version first, and the original if it has to: ${small}`, async ({
    page,
    owner,
  }) => {
    const { url } = await owner.link(
      await owner.album('Klein', [video({ small: fixture(small) })]),
    )
    await page.goto(url)
    await page.locator('.tile').click()
    await expect(page.locator('.viewer video')).toHaveJSProperty('videoWidth', width)
  })
}

test('says when a video cannot be played, and still saves it', async ({ page, owner }) => {
  const odd = video({ path: fixture('odd.mp4'), name: 'Alt.mp4' })
  const { url } = await owner.link(await owner.album('Unlesbar', [odd]))
  await page.goto(url)
  await page.locator('.tile').click()
  await expect(page.locator('.slide-message')).toContainText('kann dieses Video nicht abspielen')
  await page.getByRole('button', { name: 'Sichern', exact: true }).click()
  const [download] = await Promise.all([
    page.waitForEvent('download'),
    page.getByRole('button', { name: 'Herunterladen' }).click(),
  ])
  expect(download.suggestedFilename()).toBe('Alt.mp4')
})

test('plays without a service worker as well', async ({ browser, owner }) => {
  const { url } = await owner.link(await owner.album('Ohne', [video(mov)]))
  const context = await browser.newContext({ locale: 'de-DE', serviceWorkers: 'block' })
  const page = await context.newPage()
  await page.goto(url)
  await page.locator('.tile').click()
  const player = page.locator('.viewer video')
  await expect(player).toHaveJSProperty('videoWidth', 1280, { timeout: 30_000 })
  expect(await player.evaluate((element: HTMLVideoElement) => element.currentSrc)).toMatch(/^blob:/)
  await context.close()
})

test('a Live Photo moves on request and appears once', async ({ page, owner }) => {
  const [still, moving] = [await owner.newId(), await owner.newId()]
  const album = await owner.album('Live', [
    photo(1, { file_id: still, live_partner_id: moving }),
    video({
      path: fixture('small.mp4'),
      name: 'IMG_0001.mp4',
      mime: 'video/mp4',
      file_id: moving,
      live_partner_id: still,
      duration_ms: 3000,
    }),
  ])
  await page.goto((await owner.link(album)).url)
  await expect(page.locator('.tile')).toHaveCount(1)
  await page.locator('.tile').click()
  await page.getByRole('button', { name: 'Live-Foto abspielen' }).click()
  await expect(page.locator('.viewer video')).toHaveJSProperty('videoWidth', 320)
  await page.getByRole('button', { name: 'Zurück zum Foto' }).click()
  await expect(page.locator('.viewer video')).toHaveCount(0)
})
