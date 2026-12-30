/** A server that wants to get at photos of guests by naming itself as their recipient. */
import { Owner, expect, fixture, photo, test } from './owner.ts'

async function identityOf(someone: Owner): Promise<unknown> {
  const { url } = await someone.link(await someone.album('Fremd'))
  // The identity is no secret. `open` tells it to everybody who has a link.
  const { chromium } = await import('@playwright/test')
  const browser = await chromium.launch()
  try {
    const page = await browser.newPage()
    const [answer] = await Promise.all([
      page.waitForResponse((response) => response.url().endsWith('/open')),
      page.goto(url),
    ])
    return ((await answer.json()) as Record<string, unknown>)['owner_public_identity']
  } finally {
    await browser.close()
  }
}

test.describe('another owner', () => {
  let stranger: Owner
  let identity: unknown
  test.beforeAll(async () => {
    stranger = new Owner()
    await stranger.ready
    identity = await identityOf(stranger)
    expect(identity).toEqual(expect.any(String))
  })
  test.afterAll(() => stranger.stop())

  test('from the beginning: shows nothing and uploads nothing', async ({
    page,
    owner,
    network,
  }) => {
    const album = await owner.album('Echtes Album', [photo(1)])
    const { url } = await owner.link(album, { allow_upload: true })
    network.rewrite = (path, body) => {
      if (path.endsWith('/open')) body['owner_public_identity'] = identity
    }
    await page.goto(network.through(url))
    const heading = page.getByRole('heading', { name: 'Der Link passt nicht zum Album' })
    await expect(heading).toBeVisible()
    await expect(page.getByText('Frag die Person, die dir den Link geschickt hat')).toBeVisible()
    await expect(page.getByText('Echtes Album')).toHaveCount(0)
    await expect(page.locator('.tile')).toHaveCount(0)
    await expect(page.getByRole('button')).toHaveCount(0)
    expect(network.log.filter((line) => /\/files\/|\/uploads|\/inbox/.test(line))).toEqual([])
  })

  test('later, when the session is renewed: uploads nothing', async ({ page, owner, network }) => {
    const album = await owner.album('Echtes Album', [photo(1)])
    const { url } = await owner.link(album, { allow_upload: true })
    await page.goto(network.through(url))
    await expect(page.locator('.tile img')).toBeVisible()
    network.rewrite = (path, body) => {
      if (path.endsWith('/open')) body['owner_public_identity'] = identity
    }
    network.refuse = (path) =>
      path === '/v1/public/uploads' ? { status: 401, error: { code: 'unauthorized' } } : null
    await page.getByRole('button', { name: 'Fotos hinzufügen' }).click()
    const input = page.getByLabel('Dateien auswählen')
    await input.setInputFiles([fixture('5.jpg'), fixture('6.jpg')])
    const rows = page.getByRole('dialog').getByRole('listitem')
    for (const index of [0, 1]) {
      await expect(rows.nth(index)).toContainText('nennt eine andere Person als das Album selbst')
    }
    // Trying again changes nothing, the wrong owner stays refused.
    network.refuse = null
    const before = network.log.length
    await page.getByRole('button', { name: '5.jpg noch einmal hochladen' }).click()
    await expect(rows.nth(0)).toContainText('nennt eine andere Person als das Album selbst')
    expect(network.log.slice(before).filter((line) => /\/uploads|\/inbox/.test(line))).toEqual([])
    expect(await owner.inbox()).toEqual([])
  })
})
