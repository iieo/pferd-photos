import { button, h, icon, iconButton } from '../lib/dom.ts'
import type { FailureCode } from '../lib/failure.ts'
import { type Key, count, formatBytes, formatPercent, t } from '../lib/i18n.ts'
import { clock } from '../lib/dates.ts'
import { toFailure } from '../lib/failure.ts'
import { vault } from '../lib/vault.ts'
import type { UploadLimits } from '../lib/vault.worker.ts'
import { guardLeaving, stayAwake } from '../lib/wake.ts'
import { closeButton, openDialog } from './dialog.ts'
import { Rejected, prepare } from './prepare.ts'
import type { FromUploader, ToUploader } from './upload.worker.ts'

type State = 'waiting' | 'active' | 'done' | 'rejected' | 'failed' | 'cancelled'

interface Entry {
  file: File
  state: State
  worker: Worker | null
  settle: () => void
  row: HTMLElement
  status: HTMLElement
  bar: HTMLProgressElement
  actions: HTMLElement
}

const REASONS: Partial<Record<FailureCode, Key>> = {
  quota: 'rejectFull',
  forbidden: 'rejectForbidden',
  not_found: 'rejectForbidden',
  unauthorized: 'rejectForbidden',
  damaged: 'rejectUnreadable',
  owner_mismatch: 'rejectOwner',
}
/** Nothing else will get through either. */
const FINAL = new Set<FailureCode>(['quota', 'forbidden', 'not_found', 'unauthorized', 'owner_mismatch'])

/** Everything about uploads by guests. They go on while the dialog is closed. */
export class Uploads {
  /** Opens the dialog. Shows the progress while it is closed. */
  readonly button = button({ on: { click: () => this.#open() } })
  readonly #linkId: string
  /** Counts down with every upload. */
  readonly #left: UploadLimits
  readonly #leftText = h('p')
  readonly #entries: Entry[] = []
  readonly #list = h('ul', { class: 'uploads', attributes: { 'aria-label': t('uploadTitle') } })
  readonly #summary = h('p', { class: 'status', attributes: { role: 'status' } })
  readonly #input = h('input', {
    properties: { type: 'file', multiple: true, id: 'upload-input' },
    attributes: { accept: 'image/*,video/*,.heic,.heif,.dng,.mov', 'aria-describedby': 'upload-limits' },
    class: 'visually-hidden',
  })
  readonly #choose = h('label', { class: 'file-button', properties: { htmlFor: 'upload-input' } })
  readonly #cancelAll = button({
    text: t('uploadCancelAll'),
    on: { click: () => this.#stopAll('cancelled', 'uploadCancelled') },
  })
  readonly #content: HTMLElement
  #isRunning = false

  constructor(linkId: string, limits: UploadLimits) {
    this.#linkId = linkId
    this.#left = { ...limits }
    this.#input.addEventListener('change', () => {
      this.#add([...(this.#input.files ?? [])])
      this.#input.value = ''
    })
    this.#content = h(
      'div',
      { class: 'sheet' },
      h(
        'div',
        { class: 'sheet-head' },
        h('h1', { text: t('uploadTitle'), attributes: { id: 'upload-title' } }),
        closeButton(),
      ),
      h(
        'div',
        { class: 'upload-notes', attributes: { id: 'upload-limits' } },
        h('p', { class: 'strong', text: t('uploadReview') }),
        h('p', { text: t('uploadLocation') }),
        h('p', { text: t('uploadLimits', { size: formatBytes(limits.largest) }) }),
        this.#leftText,
      ),
      h('div', { class: 'actions' }, this.#input, this.#choose, this.#cancelAll),
      this.#summary,
      this.#list,
    )
    addEventListener('online', () => {
      for (const { worker } of this.#entries) this.#post(worker, { type: 'resume' })
    })
    this.#refresh()
  }

  #open(): void {
    openDialog(this.#content, 'upload-title')
    this.#input.focus()
  }

  #post(worker: Worker | null, message: ToUploader): void {
    worker?.postMessage(message)
  }

  #add(files: File[]): void {
    for (const file of files) {
      const status = h('span', { class: 'upload-status', text: t('uploadWaiting') })
      const bar = h('progress', {
        properties: { max: 1, value: 0, hidden: true },
        attributes: { 'aria-label': file.name },
      })
      const actions = h('span', { class: 'upload-actions' })
      const row = h(
        'li',
        {},
        h('span', { class: 'upload-name', text: file.name }),
        status,
        actions,
        bar,
      )
      const entry: Entry = {
        file,
        state: 'waiting',
        worker: null,
        settle: () => {},
        row,
        status,
        bar,
        actions,
      }
      this.#entries.push(entry)
      this.#list.append(row)
      this.#set(entry, 'waiting', t('uploadWaiting'))
    }
    void this.#run()
  }

  #set(entry: Entry, state: State, text: string): void {
    entry.state = state
    entry.status.textContent = text
    entry.row.dataset['state'] = state
    entry.bar.hidden = state !== 'active'
    const { name } = entry.file
    const isOpen = state === 'waiting' || state === 'active'
    if (isOpen && entry.actions.childElementCount === 0) {
      const cancel = iconButton('close', t('uploadCancel', { name }), () => {
        this.#stop(entry, 'cancelled', t('uploadCancelled'))
        this.#input.focus()
      })
      entry.actions.replaceChildren(cancel)
    } else if (state === 'failed' || state === 'cancelled') {
      const again = button({
        text: t('uploadAgain'),
        attributes: { 'aria-label': t('uploadRetry', { name }) },
        on: {
          click: () => {
            entry.actions.replaceChildren()
            this.#set(entry, 'waiting', t('uploadWaiting'))
            entry.actions.querySelector('button')?.focus()
            void this.#run()
          },
        },
      })
      entry.actions.replaceChildren(again)
    } else if (state === 'done') {
      entry.actions.replaceChildren(icon('check'))
    } else if (!isOpen) {
      entry.actions.replaceChildren()
    }
    this.#refresh()
  }

  #refresh(): void {
    const all = this.#entries.filter(({ state }) => state !== 'cancelled' && state !== 'rejected')
    const done = all.filter(({ state }) => state === 'done').length
    const isBusy = all.some(({ state }) => state === 'waiting' || state === 'active')
    const progress = t('uploadSummary', { done, total: all.length })
    this.#choose.textContent = t(this.#entries.length > 0 ? 'uploadMore' : 'uploadChoose')
    this.#cancelAll.hidden = !isBusy
    const { items, bytes, largest } = this.#left
    const isFull = items === 0 || bytes === 0
    this.#leftText.textContent = isFull
      ? t('rejectFull')
      : count('uploadLeft', items, { size: formatBytes(items === 1 ? Math.min(bytes, largest) : bytes) })
    this.#input.disabled = isFull
    this.#choose.hidden = isFull
    let summary = ''
    if (isBusy) summary = `${progress}. ${t('uploadOpen')}`
    else if (done > 0) summary = count('uploadAllDone', done)
    if (this.#summary.textContent !== summary) this.#summary.textContent = summary
    this.button.replaceChildren(icon('add'), isBusy ? progress : t('upload'))
  }

  #stop(entry: Entry, state: State, text: string): void {
    // The worker ends itself. After a cancellation it first deletes what was sent.
    if (state === 'cancelled' || state === 'failed') this.#post(entry.worker, { type: 'cancel' })
    entry.worker = null
    this.#set(entry, state, text)
    entry.settle()
  }

  #stopAll(state: State, reason: Key): void {
    for (const entry of this.#entries) {
      if (entry.state === 'waiting' || entry.state === 'active') this.#stop(entry, state, t(reason))
    }
  }

  /** One file after the other. */
  async #run(): Promise<void> {
    if (this.#isRunning) return
    this.#isRunning = true
    const relax = [stayAwake(), guardLeaving()]
    try {
      for (;;) {
        const entry = this.#entries.find(({ state }) => state === 'waiting')
        if (!entry) return
        await this.#upload(entry)
      }
    } finally {
      for (const undo of relax) undo()
      this.#isRunning = false
    }
  }

  async #upload(entry: Entry): Promise<void> {
    const isCancelled = () => entry.state !== 'active'
    this.#set(entry, 'active', t('uploadPreparing'))
    entry.bar.removeAttribute('value')
    try {
      if (this.#left.items === 0) throw new Rejected('rejectFull')
      if (entry.file.size > this.#left.bytes) throw new Rejected('rejectSpace')
      const prepared = await prepare(entry.file, this.#left.largest)
      const pass = await vault.guestPass([null])
      if (isCancelled()) return
      await new Promise<void>((resolve) => {
        entry.settle = resolve
        const worker = new Worker(new URL('./upload.worker.ts', import.meta.url), {
          type: 'module',
        })
        entry.worker = worker
        worker.addEventListener('message', (event: MessageEvent<FromUploader>) => {
          this.#onMessage(entry, worker, event.data)
        })
        worker.addEventListener('error', () => this.#stop(entry, 'failed', t('rejectFailed')))
        this.#post(worker, {
          type: 'upload',
          linkId: this.#linkId,
          ...pass,
          file: entry.file,
          ...prepared,
        })
      })
    } catch (error) {
      if (isCancelled()) return
      if (error instanceof Rejected) {
        const { largest, bytes } = this.#left
        const values = { size: formatBytes(largest), left: formatBytes(bytes) }
        this.#stop(entry, 'rejected', t(error.reason, values))
      } else {
        this.#fail(entry, toFailure(error).code)
      }
    }
  }

  #fail(entry: Entry, code: FailureCode): void {
    const reason = REASONS[code] ?? 'rejectFailed'
    if (FINAL.has(code)) this.#stopAll('failed', reason)
    else this.#stop(entry, code === 'damaged' ? 'rejected' : 'failed', t(reason))
  }

  #onMessage(entry: Entry, worker: Worker, message: FromUploader): void {
    if (entry.worker !== worker) return
    switch (message.type) {
      case 'progress': {
        const share = Math.min(1, message.sent / message.total)
        entry.bar.value = share
        // Another part may still report progress while the connection is already gone.
        if (entry.row.dataset['paused']) break
        entry.status.textContent = t('uploadRunning', { percent: formatPercent(share) })
        break
      }
      case 'paused':
        if (entry.row.dataset['paused']) break
        entry.row.dataset['paused'] = 'true'
        if (message.until !== null) {
          const tzOffset = -new Date().getTimezoneOffset()
          const time = clock({ takenAt: message.until, tzOffset })
          entry.status.textContent = t('uploadLater', { time })
          break
        }
        entry.status.textContent = t('uploadPaused')
        entry.actions.prepend(
          button({
            class: 'resume',
            text: t('uploadResume'),
            on: { click: () => this.#post(worker, { type: 'resume' }) },
          }),
        )
        break
      case 'running':
        if (!entry.row.dataset['paused']) break
        delete entry.row.dataset['paused']
        entry.actions.querySelector('.resume')?.remove()
        break
      case 'token':
        vault
          .guestPass([message.refused])
          .then(({ token }) => this.#post(worker, { type: 'token', token }))
          .catch((error: unknown) => {
            const { code } = toFailure(error)
            this.#stopAll('failed', code === 'owner_mismatch' ? 'rejectOwner' : 'rejectForbidden')
          })
        break
      case 'done':
        this.#left.items = Math.max(0, this.#left.items - 1)
        this.#left.bytes = Math.max(0, this.#left.bytes - message.stored)
        this.#stop(entry, 'done', t('uploadDone'))
        break
      case 'unsafe':
        this.#stop(entry, 'rejected', t('rejectUnsafe'))
        break
      case 'failed':
        this.#fail(entry, message.code)
        break
    }
  }
}
