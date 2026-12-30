// node ios/scripts/test-browser.mjs <folder>
// Does in a real browser what the tests on the iPhone ask for: "<name>.cmd" comes in, "<name>.out" goes back.
import { createRequire } from 'node:module'
import { readdirSync, readFileSync, writeFileSync, renameSync } from 'node:fs'
import { execFileSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'

const web = fileURLToPath(new URL('../../web', import.meta.url))
const { chromium } = createRequire(web + '/package.json')('@playwright/test')
const folder = process.argv[2]
const browser = await chromium.launch()
let tv
async function visit(url, password) {
  const context = await browser.newContext({ locale: 'de-DE', viewport: { width: 390, height: 800 } })
  const page = await context.newPage()
  await page.goto(url)
  if (password) {
    await page.getByLabel('Passwort', { exact: true }).fill(password)
    await page.keyboard.press('Enter')
  }
  return page
}
function change(account, sql) {
  if (!/^[\w-]+$/.test(account)) throw new Error('account')
  const database = process.env.TEST_DATABASE_URL ?? ''
  if (!['localhost', '127.0.0.1'].includes(new URL(database).hostname)) throw new Error('only on this computer')
  const hex = /^[0-9a-f]{32,64}$/.test(account) ? account : Buffer.from(account, 'base64url').toString('hex')
  return execFileSync(process.env.PSQL ?? 'psql', [database, '-qAtc', sql(`decode('${hex}', 'hex')`)]).toString().trim()
}
const actions = {
  async open(name, url, password) {
    const page = await visit(url, password)
    await Promise.race([page.locator('.tile img').first().waitFor({ timeout: 20000 }), page.getByRole('heading', { name: 'Diesen Link gibt es nicht mehr' }).waitFor({ timeout: 20000 }), page.getByLabel('Passwort', { exact: true }).waitFor({ timeout: 20000 })]).catch(() => {})
    await page.waitForTimeout(1500)
    await page.screenshot({ path: `${folder}/${name}.png` })
    const isGone = await page.getByRole('heading', { name: 'Diesen Link gibt es nicht mehr' }).count()
    const asks = await page.getByLabel('Passwort', { exact: true }).count()
    const count = await page.locator('.tile').count()
    await page.context().close()
    return isGone ? 'gone' : asks ? 'password' : `${count} photos`
  },
  async upload(name, url, password) {
    const page = await visit(url, password)
    await page.getByRole('button', { name: 'Fotos hinzufügen' }).click({ timeout: 20000 })
    await page.getByLabel('Dateien auswählen').setInputFiles([`${web}/tests/.fixtures/gps.jpg`, `${web}/tests/.fixtures/large.jpg`])
    await page.getByRole('dialog').getByRole('status').filter({ hasText: /^\d+ Dateien hochgeladen/ }).waitFor({ timeout: 40000 })
    const text = await page.getByRole('dialog').getByRole('status').textContent()
    await page.screenshot({ path: `${folder}/${name}.png` })
    await page.context().close()
    return text
  },
  async tv(name, server) {
    tv = await (await browser.newContext({ locale: 'de-DE', viewport: { width: 1280, height: 720 } })).newPage()
    await tv.goto(server + '/tv')
    await tv.locator('.code').waitFor({ timeout: 20000 })
    await tv.screenshot({ path: `${folder}/${name}.png` })
    return `${await tv.locator('.code').textContent()}|${await tv.locator('.safety').textContent()}`
  },
  async playing(name) {
    await tv.locator('.show img, .show video').first().waitFor({ timeout: 30000 })
    await tv.waitForTimeout(1000)
    await tv.screenshot({ path: `${folder}/${name}.png` })
    return 'playing'
  },
  async ended(name) {
    await tv.getByRole('heading', { name: 'Die Verbindung ist beendet' }).waitFor({ timeout: 30000 })
    await tv.screenshot({ path: `${folder}/${name}.png` })
    return 'ended'
  },
  /** Turns the clock of a waiting period back, only in a test database on this computer. */
  async elapse(name, account) {
    return change(account, (id) => `UPDATE trusted_contacts SET requested_at = requested_at - 8 * 86400000::bigint WHERE owner_id = ${id} RETURNING 1`)
  },
  /** Signs all devices of an account out, as the operator could. */
  async signout(name, account) { return change(account, (id) => `DELETE FROM sessions WHERE account_id = ${id} RETURNING 1`) },
}
const seen = new Set(readdirSync(folder))
writeFileSync(`${folder}/web-ready`, '1')
for (;;) {
  for (const file of readdirSync(folder).filter((file) => file.endsWith('.cmd') && !seen.has(file))) {
    seen.add(file)
    const name = file.slice(0, -4)
    const [action, ...rest] = readFileSync(`${folder}/${file}`, 'utf8').split('\n')
    let result
    try { result = await actions[action](name, ...rest) } catch (error) { result = 'error ' + String(error).slice(0, 400) }
    writeFileSync(`${folder}/${name}.tmp`, String(result))
    renameSync(`${folder}/${name}.tmp`, `${folder}/${name}.out`)
    console.log(name, action, result)
  }
  await new Promise((done) => setTimeout(done, 200))
}
