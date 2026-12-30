import { dateAndTime } from '../lib/dates.ts'
import { button, h, icon, iconButton } from '../lib/dom.ts'
import { t } from '../lib/i18n.ts'
import type { Item } from '../lib/item.ts'
import { isPicture } from '../lib/sniff.ts'
import { loadOriginal, loadPicture } from '../lib/vault.ts'
import { type Player, createPlayer } from '../lib/video.ts'

const SHOWN_FOR = 8000
const CONTROLS_FOR = 5000
/** What a television can hold in memory. */
const LARGEST_ORIGINAL = 40e6

/** One picture after the other, with the four arrows, OK and back of a remote control. */
export class Slideshow {
  readonly element: HTMLElement
  readonly #stage = h('div', { class: 'show-stage' })
  readonly #caption = h('p', { class: 'show-caption' })
  readonly #toggle = button({ on: { click: () => this.#setPaused(!this.#isPaused) } })
  readonly #controls: HTMLElement
  readonly #dialog: HTMLDialogElement
  readonly #onRound: () => Promise<Item[] | null>
  readonly #listeners = new AbortController()
  #items: Item[]
  #index = -1
  #turn = 0
  #isPaused = false
  #isOver = false
  #timer: ReturnType<typeof setTimeout> | undefined
  #hiding: ReturnType<typeof setTimeout> | undefined
  #player: Player | null = null
  #ahead: { item: Item; blob: Promise<Blob | null> } | null = null

  /** `onRound` returns the album as it is now, for the next round. */
  constructor(items: Item[], onRound: () => Promise<Item[] | null>, onEnd: () => void) {
    this.#items = items
    this.#onRound = onRound
    this.#controls = h(
      'div',
      { class: 'show-controls' },
      this.#caption,
      h(
        'div',
        { class: 'show-buttons' },
        iconButton('back', t('previous'), () => this.#go(-1)),
        this.#toggle,
        iconButton('forward', t('next'), () => this.#go(1)),
        button({ text: t('tvEnd'), on: { click: () => this.askToEnd() } }),
      ),
    )
    this.#dialog = h(
      'dialog',
      { attributes: { 'aria-labelledby': 'end-title' } },
      h('h1', { text: t('tvEndQuestion'), attributes: { id: 'end-title' } }),
      h(
        'div',
        { class: 'show-buttons' },
        button({
          class: 'primary',
          text: t('tvStay'),
          on: { click: () => this.#dialog.close() },
        }),
        button({ text: t('tvEnd'), on: { click: onEnd } }),
      ),
    )
    this.element = h('div', { class: 'show' }, this.#stage, this.#controls, this.#dialog)
    this.#setPaused(false)
    const { signal } = this.#listeners
    addEventListener('pointermove', () => this.#showControls(), { signal })
    addEventListener('pointerdown', () => this.#showControls(), { signal })
    this.#showControls()
    this.#go(1)
  }

  askToEnd(): void {
    if (this.#dialog.open) this.#dialog.close()
    else this.#dialog.showModal()
  }

  destroy(): void {
    this.#isOver = true
    this.#turn++
    this.#listeners.abort()
    clearTimeout(this.#timer)
    clearTimeout(this.#hiding)
    this.#player?.close()
    for (const image of this.#stage.querySelectorAll('img')) URL.revokeObjectURL(image.src)
    this.element.remove()
  }

  /** Returns whether the key meant something here. */
  onKey(key: string): boolean {
    if (key === 'Back') {
      this.askToEnd()
      return true
    }
    if (this.#dialog.open) return this.#moveFocus(key, this.#dialog)
    const isShown = this.element.classList.contains('has-controls')
    this.#showControls()
    switch (key) {
      case 'ArrowLeft':
      case 'ArrowRight':
        if (isShown && this.#moveFocus(key, this.#controls)) return true
        this.#go(key === 'ArrowLeft' ? -1 : 1)
        return true
      case 'ArrowDown':
        this.#toggle.focus()
        return true
      case 'ArrowUp':
        this.#blur()
        return true
      case 'Play':
        this.#setPaused(!this.#isPaused)
        return true
      case 'Enter':
      case ' ':
        // A focused button gets the click by itself.
        if (document.activeElement instanceof HTMLButtonElement) return false
        this.#setPaused(!this.#isPaused)
        return true
      default:
        return false
    }
  }

  /** Only while a button has the focus. Otherwise the arrows move through the photos. */
  #moveFocus(key: string, area: HTMLElement): boolean {
    const buttons = [...area.querySelectorAll('button')]
    const current = buttons.indexOf(document.activeElement as HTMLButtonElement)
    if (current === -1) return false
    const step = { ArrowLeft: -1, ArrowUp: -1, ArrowRight: 1, ArrowDown: 1 }[key]
    if (step === undefined) return false
    buttons[current + step]?.focus()
    return true
  }

  #blur(): void {
    if (document.activeElement instanceof HTMLElement) document.activeElement.blur()
  }

  #showControls(): void {
    this.element.classList.add('has-controls')
    clearTimeout(this.#hiding)
    this.#hiding = setTimeout(() => {
      if (this.#isPaused || this.#dialog.open) return
      if (this.#controls.contains(document.activeElement)) this.#blur()
      this.element.classList.remove('has-controls')
    }, CONTROLS_FOR)
  }

  #setPaused(isPaused: boolean): void {
    this.#isPaused = isPaused
    this.#toggle.replaceChildren(
      icon(isPaused ? 'play' : 'pause'),
      t(isPaused ? 'tvPlay' : 'tvPause'),
    )
    const video = this.#player?.element
    if (isPaused) {
      clearTimeout(this.#timer)
      video?.pause()
    } else {
      if (video) void video.play().catch(() => {})
      else if (this.#index >= 0) this.#schedule()
      this.#showControls()
    }
  }

  #schedule(delay = SHOWN_FOR): void {
    clearTimeout(this.#timer)
    if (!this.#isPaused && !this.#isOver) this.#timer = setTimeout(() => this.#go(1), delay)
  }

  #go(step: number): void {
    clearTimeout(this.#timer)
    const turn = ++this.#turn
    void (async () => {
      let next = this.#index + step
      if (next >= this.#items.length) {
        const items = await this.#onRound()
        if (turn !== this.#turn) return
        if (items && items.length > 0) this.#items = items
        next = 0
      }
      this.#index = (next + this.#items.length) % this.#items.length
      const item = this.#items[this.#index]
      if (item) await this.#show(item, turn)
    })()
  }

  async #show(item: Item, turn: number): Promise<void> {
    this.#caption.textContent = [item.caption, dateAndTime(item)].filter(Boolean).join('\n')
    try {
      if (item.isVideo) await this.#showVideo(item, turn)
      else await this.#showPicture(item, turn)
    } catch {
      // Damaged, or no connection right now. The next one may work.
      if (turn === this.#turn) this.#schedule(3000)
    }
  }

  #picture(item: Item): Promise<Blob | null> {
    if (this.#ahead?.item.id === item.id) return this.#ahead.blob
    if (item.kinds.includes('preview')) return loadPicture(item, 'preview')
    if (isPicture(item.mime) && item.size <= LARGEST_ORIGINAL) {
      return loadOriginal(item)
    }
    return item.kinds.includes('thumbnail')
      ? loadPicture(item, 'thumbnail')
      : Promise.resolve(null)
  }

  async #showPicture(item: Item, turn: number): Promise<void> {
    const blob = await this.#picture(item)
    if (turn !== this.#turn) return
    if (!blob) throw new Error('no picture')
    const image = h('img', {
      properties: {
        src: URL.createObjectURL(blob),
        alt: item.caption || t('photoFrom', { date: dateAndTime(item) }),
      },
    })
    try {
      await image.decode()
    } catch (error) {
      URL.revokeObjectURL(image.src)
      throw error
    }
    if (turn !== this.#turn) {
      URL.revokeObjectURL(image.src)
      return
    }
    this.#replace(image)
    this.#schedule()
    const following = this.#items[(this.#index + 1) % this.#items.length]
    if (following && !following.isVideo && following.id !== item.id) {
      this.#ahead = null
      const next = this.#picture(following)
      next.catch(() => {
        this.#ahead = null
      })
      this.#ahead = { item: following, blob: next }
    }
  }

  async #showVideo(item: Item, turn: number): Promise<void> {
    const player = createPlayer(item, {}, (next) => {
      next.catch(() => {
        if (turn === this.#turn) this.#go(1)
      })
    })
    try {
      await player.ready
    } catch (error) {
      player.close()
      throw error
    }
    if (turn !== this.#turn) {
      player.close()
      return
    }
    const { element } = player
    element.setAttribute('aria-label', t('videoFrom', { date: dateAndTime(item) }))
    this.#replace(element)
    this.#player = player
    element.addEventListener('ended', () => {
      if (turn === this.#turn) this.#go(1)
    })
    if (this.#isPaused) return
    try {
      await element.play()
    } catch {
      // Browsers only allow sound after someone pressed a button on the page.
      element.muted = true
      await element.play().catch(() => this.#schedule())
    }
  }

  #replace(next: HTMLElement): void {
    this.#player?.close()
    this.#player = null
    const old = [...this.#stage.children]
    this.#stage.append(next)
    // Removed only after the new picture has faded in.
    setTimeout(() => {
      for (const element of old) {
        if (element instanceof HTMLImageElement) URL.revokeObjectURL(element.src)
        element.remove()
      }
    }, 900)
  }
}
