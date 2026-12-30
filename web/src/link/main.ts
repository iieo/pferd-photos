import { announce, button, h, icon } from '../lib/dom.ts'
import { toFailure } from '../lib/failure.ts'
import { type Key, count, t, translatePage } from '../lib/i18n.ts'
import type { AlbumInfo, Item } from '../lib/item.ts'
import { serverInfo } from '../lib/server.ts'
import { canStream } from '../lib/stream.ts'
import { vault } from '../lib/vault.ts'
import type { Opened, PasswordParams } from '../lib/vault.worker.ts'
import { showFooter } from './footer.ts'
import { Grid } from './grid.ts'
import { save } from './save.ts'
import { Uploads } from './upload.ts'
import { Viewer } from './viewer.ts'

const app = document.querySelector<HTMLElement>('#app') ?? document.body
const footer = document.querySelector<HTMLElement>('#footer') ?? h('footer')
const server = serverInfo()

/** 32 random bytes in base64url. */
const SECRET = /^[\w-]{43}$/

function show(...children: HTMLElement[]): void {
  app.replaceChildren(...children)
}

function showLoading(text: string): HTMLElement {
  const status = h('p', { attributes: { role: 'status' }, text })
  show(h('div', { class: 'notice' }, h('div', { class: 'spinner' }), status))
  return status
}

function showNotice(title: Key, text: Key, again?: () => void): void {
  const heading = h('h1', { text: t(title), properties: { tabIndex: -1 } })
  show(
    h(
      'div',
      { class: 'notice' },
      heading,
      h('p', { text: t(text) }),
      again ? button({ class: 'primary', text: t('retry'), on: { click: again } }) : null,
    ),
  )
  heading.focus()
}

function showFailure(error: unknown, again: () => void): void {
  const { code } = toFailure(error)
  if (code === 'not_found') showNotice('goneTitle', 'goneText')
  else if (code === 'forbidden') showNotice('incompleteTitle', 'incompleteText')
  else if (code === 'owner_mismatch') showNotice('mismatchTitle', 'mismatchText')
  else if (code === 'offline') showNotice('offlineTitle', 'offlineText', again)
  else if (code === 'rate_limited') showNotice('busyTitle', 'busyText', again)
  else showNotice('brokenTitle', 'brokenText', again)
}

async function start(): Promise<void> {
  const [, linkId] = /^\/s\/([0-9a-f]{32})\/?$/.exec(location.pathname) ?? []
  const secret = location.hash.slice(1)
  if (!linkId) {
    showNotice('goneTitle', 'goneText')
    return
  }
  if (!SECRET.test(secret)) {
    showNotice('incompleteTitle', 'incompleteText')
    return
  }
  if (typeof WebAssembly !== 'object') {
    showNotice('oldTitle', 'oldText')
    return
  }
  showLoading(t('loading'))
  const again = () => void start()
  try {
    const params = await vault.info([linkId])
    if (params) askPassword(linkId, secret, params)
    else await showAlbum(linkId, await vault.open([linkId, secret, null, null]))
  } catch (error) {
    showFailure(error, again)
  }
}

function askPassword(linkId: string, secret: string, params: PasswordParams): void {
  const input = h('input', {
    properties: { type: 'password', id: 'password', required: true, autocomplete: 'current-password' },
    attributes: { 'aria-describedby': 'password-error', autocapitalize: 'none', spellcheck: 'false' },
  })
  const problem = h('p', { class: 'error', attributes: { id: 'password-error', role: 'alert' } })
  const visible = h('input', { properties: { type: 'checkbox', id: 'password-visible' } })
  visible.addEventListener('change', () => {
    input.type = visible.checked ? 'text' : 'password'
  })
  const submit = h('button', { class: 'primary', text: t('open'), properties: { type: 'submit' } })
  const complain = (key: Key) => {
    problem.textContent = t(key)
    input.setAttribute('aria-invalid', 'true')
    input.focus()
    input.select()
  }
  const send = async () => {
    if (!input.value) {
      complain('passwordEmpty')
      return
    }
    problem.textContent = ''
    input.removeAttribute('aria-invalid')
    submit.disabled = true
    submit.textContent = t('unlocking')
    let opened: Opened
    try {
      opened = await vault.open([linkId, secret, input.value, params])
    } catch (error) {
      const { code } = toFailure(error)
      if (code === 'forbidden') complain('passwordWrong')
      else if (code === 'offline') complain('offlineText')
      else if (code === 'rate_limited') complain('busyText')
      else showFailure(error, () => void start())
      return
    } finally {
      submit.disabled = false
      submit.textContent = t('open')
    }
    input.value = ''
    await showAlbum(linkId, opened).catch((error: unknown) =>
      showFailure(error, () => void start()),
    )
  }
  const form = h(
    'form',
    {
      class: 'notice',
      properties: { noValidate: true },
      on: {
        submit: (event) => {
          event.preventDefault()
          if (!submit.disabled) void send()
        },
      },
    },
    h('h1', { text: t('passwordTitle') }),
    h('p', { text: t('passwordText') }),
    h('label', { text: t('password'), properties: { htmlFor: 'password' } }),
    input,
    problem,
    h('label', { class: 'checkbox', properties: { htmlFor: 'password-visible' } }, visible, t('passwordShow')),
    submit,
  )
  show(form)
  input.focus()
}

function countText(items: readonly Item[]): string {
  const videos = items.filter((item) => item.isVideo).length
  const photos = items.length - videos
  if (videos === 0) return count('photos', photos)
  if (photos === 0) return count('videos', videos)
  return t('and', { a: count('photos', photos), b: count('videos', videos) })
}

async function showAlbum(linkId: string, opened: Opened): Promise<void> {
  const status = showLoading(t('loading'))
  const album = await vault.album([], {
    progress: (n) => {
      if (n >= 500) status.textContent = t('loadingCount', { n })
    },
  })
  const uploads = opened.upload ? new Uploads(linkId, opened.upload) : null
  render(album, uploads)
  // Ready before the first video is opened.
  setTimeout(() => void canStream(), 0)
}

function render(album: AlbumInfo, uploads: Uploads | null): void {
  const { items, liveVideos } = album
  const heading = h('h1', { text: album.name || t('unnamed'), properties: { tabIndex: -1 } })
  const texts = [
    h('p', { class: 'count', text: items.length > 0 ? countText(items) : '' }),
    album.description && h('p', { class: 'description', text: album.description }),
    album.unreadable > 0 && h('p', { text: count('unreadable', album.unreadable) }),
  ]
  const buttons = h('div', { class: 'actions' })
  const header = h('header', { class: 'album-head' }, h('div', {}, heading, ...texts), buttons)
  if (items.length === 0) {
    if (uploads) buttons.append(uploads.button)
    show(
      header,
      h(
        'div',
        { class: 'notice' },
        h('h2', { text: t('emptyTitle') }),
        h('p', { text: t('emptyText') }),
      ),
    )
    heading.focus()
    return
  }

  const selectionText = h('strong')
  let repeat: ReturnType<typeof setTimeout> | undefined
  const saveSelected = button(
    { class: 'primary', on: { click: () => save(grid.selection, liveVideos) } },
    icon('save'),
    t('save'),
  )
  const bar = h(
    'div',
    { class: 'selection', properties: { hidden: true } },
    selectionText,
    button({
      text: t('done'),
      on: {
        click: () => {
          grid.setSelecting(false)
          select.focus()
        },
      },
    }),
    saveSelected,
  )
  const grid = new Grid(items, {
    open: (index) => openViewer(index),
    selection: (selected, isSelecting) => {
      bar.hidden = !isSelecting
      // Keeps its place, so that the photos do not jump under the finger.
      select.classList.toggle('invisible', isSelecting)
      saveSelected.disabled = selected.length === 0
      const text = count('selected', selected.length)
      selectionText.textContent = text
      if (isSelecting) announce(text)
    },
    problem: (code) => {
      if (code === null) {
        if (navigator.onLine) connection.hidden = true
        return
      }
      if (code !== 'unauthorized' && code !== 'offline') return
      connection.textContent = t(code === 'unauthorized' ? 'endedNotice' : 'offlineNotice')
      connection.hidden = false
      if (code === 'offline') {
        clearTimeout(repeat)
        repeat = setTimeout(() => grid.reload(), 10_000)
      }
    },
  })
  const select = button({
    text: t('select'),
    on: {
      click: () => {
        grid.setSelecting(true)
        grid.element.querySelector<HTMLElement>('.tile[tabindex="0"]')?.focus()
      },
    },
  })
  const saveAll = button(
    { class: 'primary', on: { click: () => save(items, liveVideos) } },
    icon('save'),
    t('saveAll'),
  )
  buttons.append(saveAll, select, ...(uploads ? [uploads.button] : []))

  let viewer: Viewer | null = null
  const openViewer = (index: number) => {
    // The address stays the same, so the secret is not written anywhere else.
    history.pushState({ viewer: true }, '')
    viewer = new Viewer(items, liveVideos, index, {
      save: (item) => save([item], liveVideos),
      close: (last) => {
        viewer = null
        grid.focus(last)
      },
    })
  }
  addEventListener('popstate', () => viewer?.dismiss())
  document.addEventListener('keydown', (event) => {
    if (event.key === 'Escape' && grid.isSelecting && !document.querySelector('dialog[open]')) {
      grid.setSelecting(false)
      select.focus()
    }
  })
  addEventListener('online', () => {
    connection.hidden = true
    grid.reload()
  })
  addEventListener('offline', () => {
    connection.textContent = t('offlineNotice')
    connection.hidden = false
  })
  const connection = h('p', {
    class: 'connection',
    text: t('offlineNotice'),
    attributes: { role: 'status' },
    properties: { hidden: navigator.onLine },
  })
  show(header, connection, grid.element, bar)
  heading.focus({ preventScroll: true })
}

translatePage('title')
// Someone put another link into the same tab.
addEventListener('hashchange', () => location.reload())
if (history.state) history.replaceState(null, '')
void server.then((info) => showFooter(footer, info))
void start().catch((error: unknown) => showFailure(error, () => void start()))
