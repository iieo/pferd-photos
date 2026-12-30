import { downloadZip, predictLength } from 'client-zip'

import { button, h } from '../lib/dom.ts'
import { type Failure, toFailure } from '../lib/failure.ts'
import { type Key, count, formatBytes, t } from '../lib/i18n.ts'
import type { Item } from '../lib/item.ts'
import { isMedia, safeName, uniqueNames } from '../lib/names.ts'
import { canStream, openStream } from '../lib/stream.ts'
import { loadBlob, readAll } from '../lib/vault.ts'
import { guardLeaving, stayAwake } from '../lib/wake.ts'
import { closeButton, openDialog } from './dialog.ts'
import { brokenName, filledUp, isOnlyThisFile } from './broken.ts'
import { makePacks } from './packs.ts'
import { type Sharing, sharing } from './platform.ts'

/** Up to this size a file is put together in memory. */
const SMALL = 100e6
/** What a browser without a service worker can hold at once. */
const LARGEST_IN_MEMORY = 400e6

interface NamedFile {
  item: Item
  name: string
  size: number
}

const named = (items: readonly Item[]): NamedFile[] => {
  const names = uniqueNames(items.map((item) => safeName(item.name, item.mime)))
  return items.map((item, index) => ({ item, name: names[index] ?? 'Foto.bin', size: item.size }))
}

const total = (files: readonly NamedFile[]) => files.reduce((sum, file) => sum + file.size, 0)

function failureText(failure: Failure): Key {
  if (failure.code === 'offline') return 'failedOffline'
  if (failure.code === 'damaged' || failure.code === 'newer_version') return 'failedDamaged'
  if (failure.code === 'unauthorized') return 'endedNotice'
  return 'failed'
}

function follow(url: string, name?: string): void {
  const link = h('a', { properties: { href: url, rel: 'noopener' } })
  if (name !== undefined) link.download = name
  document.body.append(link)
  link.click()
  link.remove()
}

function saveBlob(blob: Blob, name: string): void {
  // Without a type of its own a browser never opens it as a page.
  const url = URL.createObjectURL(new Blob([blob], { type: 'application/octet-stream' }))
  follow(url, name)
  setTimeout(() => URL.revokeObjectURL(url), 60_000)
}

/** Hands a running download to the browser and resolves when everything was passed on. */
function streamDownload(
  name: string,
  size: number | null,
  read: (signal: AbortSignal) => AsyncIterable<Uint8Array>,
  signal: AbortSignal,
): Promise<'done' | 'cancelled'> {
  return new Promise((resolve, reject) => {
    const inner = new AbortController()
    let problem: unknown = null
    const stream = openStream({
      size,
      type: 'application/octet-stream',
      name,
      read: async function* (_from, _to, stop) {
        stop.addEventListener('abort', () => inner.abort(), { once: true })
        try {
          yield* read(inner.signal)
        } catch (error) {
          problem = error
          throw error
        }
      },
      onEnd: (result) => {
        stream.close()
        if (result === 'failed' && !signal.aborted) reject(toFailure(problem))
        else resolve(result === 'done' ? 'done' : 'cancelled')
      },
    })
    signal.addEventListener('abort', () => inner.abort(), { once: true })
    follow(stream.url)
  })
}

/** Everything that happens inside the dialog for saving. */
class SaveDialog {
  readonly #items: Item[]
  readonly #withLive: Item[]
  readonly #share: Sharing | null
  readonly #status = h('p', { class: 'status', attributes: { role: 'status' } })
  readonly #bar = h('progress', { properties: { hidden: true } })
  readonly #actions = h('div', { class: 'actions' })
  readonly #title = h('h1')
  readonly #text = h('p')
  #controller = new AbortController()
  #isBusy = false
  /** Files that could not be saved, each with the text about it. */
  readonly #broken = new Map<string, string>()
  readonly #losses = h('div', { class: 'losses', attributes: { role: 'status' } })

  constructor(items: Item[], liveVideos: ReadonlyMap<string, Item>) {
    this.#items = items
    this.#withLive = items.flatMap((item) => {
      const video = liveVideos.get(item.id)
      return video ? [item, video] : [item]
    })
    this.#share = sharing()
  }

  open(): void {
    this.#title.id = 'save-title'
    const content = h(
      'div',
      { class: 'sheet' },
      h(
        'div',
        { class: 'sheet-head' },
        this.#title,
        closeButton(),
      ),
      this.#text,
      this.#bar,
      this.#status,
      this.#losses,
      this.#actions,
    )
    openDialog(
      content,
      'save-title',
      () => this.#controller.abort(),
      // What is missing stays on the screen until somebody has really closed it.
      () => this.#isBusy || this.#broken.size > 0,
    )
    this.#choose()
  }

  #choose(): void {
    const size = this.#items.reduce((sum, item) => sum + item.size, 0)
    this.#title.textContent = t('save')
    this.#text.textContent = count('files', this.#items.length, { size: formatBytes(size) })
    this.#bar.hidden = true
    this.#status.textContent = ''
    const buttons: HTMLElement[] = []
    const { phone } = this.#share ?? {}
    if (phone) {
      buttons.push(
        button({
          class: 'primary',
          text: t(phone === 'ios' ? 'saveToPhotos' : 'saveToPhone'),
          on: { click: () => void this.#sharePacks() },
        }),
      )
    }
    const isSingle = this.#withLive.length === 1
    buttons.push(
      button({
        class: phone ? '' : 'primary',
        text: t(isSingle ? 'download' : 'downloadZip'),
        on: { click: () => void (isSingle ? this.#single() : this.#zip()) },
      }),
    )
    this.#show(buttons)
  }

  #show(buttons: HTMLElement[]): void {
    this.#actions.replaceChildren(...buttons)
    // The button that had the focus is gone.
    buttons[0]?.focus()
  }

  #begin(): AbortSignal {
    this.#controller.abort()
    this.#controller = new AbortController()
    this.#bar.hidden = false
    this.#bar.removeAttribute('value')
    this.#show([
      button({
        text: t('cancel'),
        on: {
          click: () => {
            this.#controller.abort()
            this.#choose()
          },
        },
      }),
    ])
    return this.#controller.signal
  }

  #progress(done: number, all: number): void {
    this.#bar.max = Math.max(all, 1)
    this.#bar.value = Math.min(done, all)
  }

  /** Runs something that takes a while, and shows how it ended. */
  async #run(work: (signal: AbortSignal) => Promise<void>): Promise<void> {
    const signal = this.#begin()
    const relax = [stayAwake(), guardLeaving()]
    this.#isBusy = true
    try {
      await work(signal)
    } catch (error) {
      const failure = toFailure(error)
      if (signal.aborted || failure.code === 'aborted') return
      this.#choose()
      this.#status.textContent = t(failureText(failure))
      this.#showLosses()
    } finally {
      for (const undo of relax) undo()
      if (this.#controller.signal === signal) this.#isBusy = false
    }
  }

  #forgetLosses(): void {
    this.#broken.clear()
    this.#losses.replaceChildren()
  }

  #showLosses(): void {
    if (this.#broken.size === 0) return
    const names = Array.from(this.#broken.values(), (text) => h('li', { text }))
    const list = h('ul', { properties: { tabIndex: names.length > 4 ? 0 : -1 } }, ...names)
    this.#losses.replaceChildren(h('p', { text: count('broken', names.length) }), list)
  }

  #finish(message: Key): void {
    this.#bar.hidden = true
    this.#status.textContent = t(message)
    this.#showLosses()
    this.#show([
      button({
        class: 'primary',
        text: t('done'),
        on: { click: (event) => (event.target as Element).closest('dialog')?.close() },
      }),
    ])
  }

  #single(): Promise<void> {
    this.#forgetLosses()
    return this.#run(async (signal) => {
      const [file] = named(this.#withLive)
      if (file) await downloadFile(file, signal, (done) => this.#progress(done, file.size))
      if (!signal.aborted) this.#finish('downloadDone')
    })
  }

  // Sharing

  async #sharePacks(): Promise<void> {
    const share = this.#share
    if (!share) return
    this.#forgetLosses()
    const isAccepted = ({ item, name }: NamedFile) =>
      navigator.canShare({ files: [new File([], name, { type: item.mime })] })
    const files = named(this.#items)
    const accepted = files.filter((file) => isMedia(file.item.mime) && isAccepted(file))
    const { packs, left } = makePacks(accepted, share.limits)
    const isIn = new Set(accepted)
    left.push(...files.filter((file) => !isIn.has(file)))
    this.#title.textContent = t(share.phone === 'ios' ? 'saveToPhotos' : 'saveToPhone')
    const hint = t(share.phone === 'ios' ? 'shareHintIos' : 'shareHintAndroid')
    this.#text.textContent =
      packs.length > 1 ? `${t('packs', { n: packs.length })} ${hint}` : hint
    await this.#preparePack(packs, 0, left)
  }

  #preparePack(packs: NamedFile[][], index: number, left: NamedFile[]): Promise<void> {
    const pack = packs[index]
    if (!pack) {
      this.#afterPacks(left)
      return Promise.resolve()
    }
    return this.#run(async (signal) => {
      const all = total(pack)
      const ready: File[] = []
      let done = 0
      for (const { item, name } of pack) {
        const label = packs.length > 1 ? `${t('pack', { i: index + 1, n: packs.length })}. ` : ''
        this.#status.textContent =
          label + t('preparing', { done: ready.length + 1, total: pack.length })
        try {
          const blob = await loadBlob(item, 'original', item.mime, signal, (bytes) => {
            done += bytes
            this.#progress(done, all)
          })
          ready.push(
            new File([blob], name, { type: item.mime, lastModified: Math.max(0, item.takenAt) }),
          )
        } catch (error) {
          if (!isOnlyThisFile(error)) throw error
          this.#broken.set(name, name)
        }
      }
      if (ready.length === 0) {
        void this.#preparePack(packs, index + 1, left)
        return
      }
      this.#offerPack(ready, packs, index, left)
    })
  }

  /** Browsers only open the share sheet right after a tap, so every pack needs its own. */
  #offerPack(files: File[], packs: NamedFile[][], index: number, left: NamedFile[]): void {
    this.#bar.hidden = true
    this.#status.textContent =
      packs.length > 1 ? t('packReady', { i: index + 1 }) : ''
    const share = button({
      class: 'primary',
      text: count('sharePack', files.length),
      on: {
        click: () => {
          share.disabled = true
          navigator
            .share({ files })
            .then(() => this.#preparePack(packs, index + 1, left))
            .catch((error: unknown) => {
              share.disabled = false
              const isCancelled = error instanceof DOMException && error.name === 'AbortError'
              this.#status.textContent = t(isCancelled ? 'shareCancelled' : 'shareRefused')
              if (!isCancelled) this.#show([this.#zipButton()])
              else share.focus()
            })
        },
      },
    })
    this.#show([share])
  }

  #zipButton(): HTMLButtonElement {
    return button({
      class: 'primary',
      text: t('downloadZip'),
      on: { click: () => void this.#zip() },
    })
  }

  #afterPacks(left: NamedFile[]): void {
    if (left.length === 0) {
      this.#text.textContent = ''
      this.#finish('shareDone')
      return
    }
    this.#bar.hidden = true
    this.#text.textContent = count('shareLeft', left.length)
    this.#status.textContent = ''
    this.#show([
      button({
        class: 'primary',
        text: t('download'),
        on: {
          click: () =>
            void this.#run(async (signal) => {
              const all = total(left)
              let before = 0
              for (const file of left) {
                try {
                  await downloadFile(file, signal, (done) => this.#progress(before + done, all))
                } catch (error) {
                  if (!isOnlyThisFile(error)) throw error
                  this.#broken.set(file.name, file.name)
                }
                before += file.size
              }
              if (!signal.aborted) this.#finish('downloadDone')
            }),
        },
      }),
    ])
  }

  // ZIP

  async #zip(): Promise<void> {
    this.#forgetLosses()
    const files = named(this.#withLive)
    this.#title.textContent = t('downloadZip')
    this.#text.textContent = t('zipHint')
    if (await canStream()) {
      await this.#run(async (signal) => {
        this.#status.textContent = t('zipRunning')
        const all = total(files)
        let done = 0
        const size = Number(predictLength(files.map((file) => ({ name: file.name, size: file.size }))))
        const result = await streamDownload(
          `${t('title')}.zip`,
          size,
          (stop) =>
            zipStream(files, stop, this.#broken, (bytes) => {
              done += bytes
              this.#progress(done, all)
            }),
          signal,
        )
        if (signal.aborted) return
        this.#finish(result === 'done' ? 'zipDone' : 'zipCancelled')
      })
      return
    }
    const { packs, left } = makePacks(files, { files: 5000, bytes: LARGEST_IN_MEMORY })
    const [tooLarge] = left
    if (packs.length > 1) this.#text.textContent = t('zipParts', { n: packs.length })
    if (tooLarge) {
      this.#text.textContent += ` ${t('zipTooLarge', {
        name: tooLarge.name,
        size: formatBytes(tooLarge.size),
      })}`
    }
    if (packs.length > 0) await this.#zipPart(packs, 0)
    else this.#show([])
  }

  #zipPart(packs: NamedFile[][], index: number): Promise<void> {
    return this.#run(async (signal) => {
      const pack = packs[index] ?? []
      const all = total(pack)
      let done = 0
      const parts: Uint8Array<ArrayBuffer>[] = []
      const stream = zipStream(pack, signal, this.#broken, (bytes) => {
        done += bytes
        this.#progress(done, all)
      })
      if (packs.length > 1) {
        this.#status.textContent = t('pack', { i: index + 1, n: packs.length })
      }
      for await (const part of stream) parts.push(part as Uint8Array<ArrayBuffer>)
      const suffix = packs.length > 1 ? ` ${index + 1}` : ''
      const blob = new Blob(parts)
      if (packs.length === 1) {
        saveBlob(blob, `${t('title')}.zip`)
        this.#finish('zipDone')
        return
      }
      this.#bar.hidden = true
      this.#show([
        button({
          class: 'primary',
          text: t('zipPart', { i: index + 1, n: packs.length }),
          on: {
            click: () => {
              saveBlob(blob, `${t('title')}${suffix}.zip`)
              if (index + 1 < packs.length) void this.#zipPart(packs, index + 1)
              else this.#finish('zipDone')
            },
          },
        }),
      ])
    })
  }
}

async function* zipStream(
  files: readonly NamedFile[],
  signal: AbortSignal,
  broken: Map<string, string>,
  progress: (bytes: number) => void,
): AsyncGenerator<Uint8Array> {
  const taken = new Set(files.map((file) => file.name.toLowerCase()))
  async function* inputs() {
    for (const { item, name, size } of files) {
      // The ZIP writes these bytes in front of the file and once more at the very end.
      const label = new TextEncoder().encode(name)
      let isWritten = false
      const parts = filledUp(readAll(item, 'original', signal), size, () => {
        const inside = brokenName(name, t('brokenMark'), taken)
        if (inside === null) {
          broken.set(name, t('brokenSame', { name }))
          return
        }
        label.set(new TextEncoder().encode(inside))
        taken.add(inside.toLowerCase())
        // Unpacking on a Mac takes the name in front, most others the one at the end.
        broken.set(name, t(isWritten ? 'brokenEither' : 'brokenInside', { name, inside }))
      })
      // Most broken files already fail here, before their name is written.
      const first = await parts.next()
      isWritten = true
      const read = async function* () {
        for (let next = first; !next.done; next = await parts.next()) {
          progress(next.value.length)
          yield next.value as Uint8Array<ArrayBuffer>
        }
      }
      const lastModified = new Date(Math.max(item.takenAt, 315_619_200_000))
      yield { name: label, size, lastModified, input: read() }
    }
  }
  const { body } = downloadZip(inputs())
  if (!body) return
  const reader = body.getReader()
  try {
    for (;;) {
      const { value, done } = await reader.read()
      if (done) return
      yield value
    }
  } finally {
    await reader.cancel().catch(() => {})
  }
}

async function downloadFile(
  { item, name, size }: NamedFile,
  signal: AbortSignal,
  progress: (done: number) => void,
): Promise<void> {
  let done = 0
  const add = (bytes: number) => {
    done += bytes
    progress(done)
  }
  if (size > SMALL && (await canStream())) {
    const read = async function* (stop: AbortSignal) {
      for await (const part of readAll(item, 'original', stop)) {
        add(part.length)
        yield part
      }
    }
    await streamDownload(name, size, read, signal)
    return
  }
  const blob = await loadBlob(item, 'original', 'application/octet-stream', signal, add)
  saveBlob(blob, name)
}

/** Opens the dialog with all ways to save on this device. */
export function save(items: Item[], liveVideos: ReadonlyMap<string, Item>): void {
  if (items.length > 0) new SaveDialog(items, liveVideos).open()
}
