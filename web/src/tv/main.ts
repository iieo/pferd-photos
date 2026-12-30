import { encode } from 'uqr'

import { button, h } from '../lib/dom.ts'
import { sleep } from '../lib/api.ts'
import { toFailure } from '../lib/failure.ts'
import { t, translatePage } from '../lib/i18n.ts'
import { serverInfo } from '../lib/server.ts'
import { canStream } from '../lib/stream.ts'
import { vault } from '../lib/vault.ts'
import { stayAwake } from '../lib/wake.ts'
import { Slideshow } from './slideshow.ts'

/** The service worker for videos only covers addresses below `/s/`. */
const HOME = '/s/tv.html'
const ASK_FOR_ALBUM = 3000
const ASK_IF_OVER = 10_000

const app = document.querySelector<HTMLElement>('#app') ?? document.body
const appName = serverInfo().then((info) => info?.name || t('tvAppName'))

let show: Slideshow | null = null
let isConnected = false
/** Counts up whenever a new session begins, so that old loops stop. */
let session = 0

function display(...children: HTMLElement[]): void {
  show?.destroy()
  show = null
  app.replaceChildren(...children)
}

function qrCode(text: string): SVGSVGElement {
  const { size, data } = encode(text, { ecc: 'M', border: 3 })
  const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg')
  svg.setAttribute('viewBox', `0 0 ${size} ${size}`)
  svg.setAttribute('role', 'img')
  svg.setAttribute('aria-label', t('tvQr'))
  svg.classList.add('qr')
  const path = document.createElementNS('http://www.w3.org/2000/svg', 'path')
  path.setAttribute(
    'd',
    data
      .flatMap((row, y) => row.map((isDark, x) => (isDark ? `M${x} ${y}h1v1h-1z` : '')))
      .join(''),
  )
  svg.append(path)
  return svg
}

/** Someone scanned the code with the camera instead of the app. */
async function showOnPhone(): Promise<void> {
  display(
    h(
      'div',
      { class: 'message' },
      h('h1', { text: t('tvPhoneTitle') }),
      h('p', { text: t('tvPhoneText', { app: await appName }) }),
    ),
  )
}

function showProblem(text: string): void {
  let status = document.querySelector<HTMLElement>('.problem')
  if (!status) {
    if (!text) return
    status = h('p', { class: 'problem', attributes: { role: 'status' } })
    document.body.append(status)
  }
  status.textContent = text
}

async function connect(): Promise<void> {
  const mine = ++session
  isConnected = false
  showProblem('')
  display(h('p', { class: 'message', text: t('tvPreparing'), attributes: { role: 'status' } }))
  for (;;) {
    let shown: { code: string; safetyCode: string }
    try {
      shown = await vault.startTelevision([])
    } catch {
      if (mine !== session) return
      showProblem(t('tvOffline'))
      await sleep(5000)
      continue
    }
    if (mine !== session) return
    showProblem('')
    await showCode(shown)
    const albumId = await waitForAlbum(mine)
    if (mine !== session) return
    if (albumId) {
      isConnected = true
      await play(mine, albumId)
      return
    }
    // The code was not used in time, so there is a new one.
  }
}

async function showCode({ code, safetyCode }: { code: string; safetyCode: string }) {
  const address = `${location.origin}/tv#${code}.${safetyCode.replaceAll(' ', '')}`
  const name = await appName
  display(
    h(
      'div',
      { class: 'connect' },
      h(
        'div',
        { class: 'connect-text' },
        h('h1', { text: t('tvTitle') }),
        h('p', { text: t('tvStep', { app: name }) }),
        h(
          'dl',
          {},
          h('dt', { text: t('tvCode') }),
          h('dd', { class: 'code', text: `${code.slice(0, 4)} ${code.slice(4)}` }),
          h('dt', { text: t('tvSafety') }),
          h('dd', { class: 'safety', text: safetyCode }),
        ),
        h('p', { class: 'quiet', text: t('tvSafetyText') }),
      ),
      h('div', { class: 'connect-qr' }),
    ),
  )
  document.querySelector('.connect-qr')?.append(qrCode(address))
}

/** Null if the code has expired. */
async function waitForAlbum(mine: number): Promise<string | null> {
  while (mine === session) {
    await sleep(ASK_FOR_ALBUM)
    if (mine !== session) return null
    try {
      const id = await vault.televisionAlbum([])
      showProblem('')
      if (id) return id
    } catch (error) {
      if (toFailure(error).code === 'unauthorized') return null
      showProblem(t('tvOffline'))
    }
  }
  return null
}

async function loadAlbum(mine: number) {
  for (;;) {
    try {
      return (await vault.album([])).items
    } catch (error) {
      if (toFailure(error).code !== 'offline') throw error
      if (mine !== session) return null
      showProblem(t('tvOffline'))
      await sleep(5000)
    }
  }
}

async function play(mine: number, first: string): Promise<void> {
  let albumId = first
  let isEmpty = true
  const load = async () => {
    display(h('p', { class: 'message', text: t('tvLoading'), attributes: { role: 'status' } }))
    await canStream()
    await fill()
  }
  const fill = async () => {
    const items = await loadAlbum(mine)
    if (mine !== session || !items) return
    isEmpty = items.length === 0
    if (isEmpty) {
      display(
        h(
          'div',
          { class: 'message' },
          h('p', { text: t('tvEmpty') }),
          button({ text: t('tvEnd'), on: { click: end } }),
        ),
      )
      app.querySelector('button')?.focus()
      return
    }
    display()
    show = new Slideshow(items, () => loadAlbum(mine).catch(() => null), end)
    app.append(show.element)
  }
  const relax = stayAwake()
  try {
    await load()
    while (mine === session) {
      await sleep(ASK_IF_OVER)
      if (mine !== session) return
      try {
        const id = await vault.televisionAlbum([])
        showProblem('')
        if (id && id !== albumId) {
          albumId = id
          await load()
        } else if (isEmpty) {
          await fill()
        }
      } catch (error) {
        if (toFailure(error).code !== 'offline') throw error
        showProblem(t('tvOffline'))
      }
    }
  } catch {
    if (mine === session) showEnd()
  } finally {
    relax()
  }
}

function end(): void {
  void vault.endTelevision([]).catch(() => {})
  showEnd()
}

function showEnd(): void {
  session++
  isConnected = false
  showProblem('')
  const again = button({
    class: 'primary',
    text: t('tvNew'),
    on: { click: () => void connect() },
  })
  display(
    h(
      'div',
      { class: 'message' },
      h('h1', { text: t('tvEndedTitle') }),
      h('p', { text: t('tvEndedText') }),
      again,
    ),
  )
  again.focus()
}

/** Remote controls name their keys differently. The numbers are Samsung and LG. */
function remoteKey(event: KeyboardEvent): string {
  if (['GoBack', 'BrowserBack', 'Escape', 'Backspace', 'XF86Back'].includes(event.key)) {
    return 'Back'
  }
  if ([10009, 461].includes(event.keyCode)) return 'Back'
  if (['MediaPlayPause', 'MediaPlay', 'MediaPause'].includes(event.key)) return 'Play'
  if ([415, 19, 10252].includes(event.keyCode)) return 'Play'
  return event.key
}

function run(): void {
  document.addEventListener('keydown', (event) => {
    if (show?.onKey(remoteKey(event))) event.preventDefault()
  })
  addEventListener('pagehide', () => {
    if (isConnected) void vault.endTelevision([]).catch(() => {})
  })
  void connect()
}

translatePage('tvTitle')
if (/^#[2-9A-HJ-NP-Z]{8}\.\d{20}$/i.test(location.hash)) void showOnPhone()
else if (location.pathname === HOME) run()
else location.replace(HOME)
