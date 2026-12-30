import { clock, dateAndTime, duration, longDate } from '../lib/dates.ts'
import { announce, button, h, icon, iconButton, prefersLessMotion } from '../lib/dom.ts'
import { isAborted } from '../lib/failure.ts'
import { formatBytes, t } from '../lib/i18n.ts'
import type { Item } from '../lib/item.ts'
import { loadOriginal, loadPicture } from '../lib/vault.ts'
import { type Player, createPlayer } from '../lib/video.ts'
import { isPicture } from '../lib/sniff.ts'
import { knownThumbnail } from './thumbnails.ts'
import { RESTING, type View, clamp, fit, zoomAt } from './zoom.ts'

/** Above this the original is not loaded for a closer look. */
const LARGEST_ORIGINAL = 60e6
/** Shown sharply from this scale on. */
const SHARP_FROM = 1.4
/** The controls of a video at its lower edge keep their own gestures. */
const VIDEO_CONTROLS = 90

interface Events {
  save: (item: Item) => void
  close: (index: number) => void
}

class Slide {
  readonly element = h('div', { class: 'slide' })
  readonly item: Item
  readonly #controller = new AbortController()
  readonly #liveVideo: Item | undefined
  readonly #message = h('p', { class: 'slide-message', properties: { hidden: true } })
  #image: HTMLImageElement | null = null
  #urls: string[] = []
  #player: Player | null = null
  #view: View = RESTING
  #isSharp = false

  constructor(item: Item, liveVideo: Item | undefined) {
    this.item = item
    this.#liveVideo = liveVideo
    this.element.append(this.#message)
    if (!item.isVideo) void this.#showPicture()
    else this.#poster()
  }

  get view(): View {
    return this.#view
  }

  get player(): Player | null {
    return this.#player
  }

  set view(view: View) {
    const stage = { width: this.element.clientWidth, height: this.element.clientHeight }
    this.#view = clamp(view, stage, fit(stage, this.#size()))
    const { scale, x, y } = this.#view
    if (this.#image) this.#image.style.transform = `translate(${x}px, ${y}px) scale(${scale})`
    if (scale > SHARP_FROM) void this.#sharpen()
  }

  /** The slide is the one on the screen. */
  activate(): void {
    if (this.item.isVideo) this.play(this.item, false)
  }

  deactivate(): void {
    this.view = RESTING
    this.stop()
  }

  playLive(): boolean {
    if (!this.#liveVideo) return false
    if (this.#player) this.stop()
    else this.play(this.#liveVideo, true)
    return this.#player !== null
  }

  play(item: Item, isLive: boolean): void {
    if (this.#player) return
    this.#say(null)
    const properties = { controls: !isLive, loop: isLive, tabIndex: isLive ? -1 : 0 }
    const player = createPlayer(item, properties, (next) => void started(next))
    this.#player = player
    player.element.setAttribute('aria-label', this.label())
    player.element.classList.add('is-loading')
    this.element.append(player.element)
    this.element.setAttribute('aria-busy', 'true')
    const started = async (attempt: Promise<void>) => {
      try {
        await attempt
        if (this.#player !== player) return
        player.element.classList.remove('is-loading')
        // Refused without a tap. The controls are there then.
        await player.element.play().catch(() => {})
      } catch (error) {
        if (this.#player !== player || isAborted(error)) return
        this.stop()
        this.#say(t('videoFailed'))
        announce(t('videoFailed'))
      } finally {
        this.element.removeAttribute('aria-busy')
      }
    }
    void started(player.ready)
  }

  stop(): void {
    this.#player?.close()
    this.#player?.element.remove()
    this.#player = null
    this.element.removeAttribute('aria-busy')
  }

  destroy(): void {
    this.#controller.abort()
    this.stop()
    for (const url of this.#urls) URL.revokeObjectURL(url)
    this.element.remove()
  }

  label(): string {
    const { caption, isVideo } = this.item
    return caption || t(isVideo ? 'videoFrom' : 'photoFrom', { date: dateAndTime(this.item) })
  }

  #size() {
    const image = this.#image
    return image?.naturalWidth
      ? { width: image.naturalWidth, height: image.naturalHeight }
      : { width: this.item.width, height: this.item.height }
  }

  #say(text: string | null, isQuiet = false): void {
    this.#message.textContent = text
    this.#message.hidden = text === null
    this.#message.classList.toggle('is-quiet', isQuiet)
  }

  /** Resolves with false if the browser cannot decode the picture. */
  async #display(blob: Blob): Promise<boolean> {
    const url = URL.createObjectURL(blob)
    this.#urls.push(url)
    const image = h('img', { properties: { src: url, alt: this.label(), draggable: false } })
    try {
      await image.decode()
    } catch {
      return false
    }
    if (this.#controller.signal.aborted) return true
    if (this.#image) this.#image.replaceWith(image)
    else this.element.prepend(image)
    this.#image = image
    this.view = this.#view
    return true
  }

  #poster(): void {
    const known = knownThumbnail(this.item)
    if (known) void this.#display(known)
  }

  async #showPicture(): Promise<void> {
    this.#poster()
    this.element.setAttribute('aria-busy', 'true')
    const { signal } = this.#controller
    try {
      const { kinds } = this.item
      for (const kind of ['preview', 'thumbnail'] as const) {
        if (!kinds.includes(kind)) continue
        if (kind === 'thumbnail' && (await this.#sharpen())) return
        const blob = await loadPicture(this.item, kind, signal)
        if (!blob || !(await this.#display(blob))) continue
        if (kind === 'thumbnail') this.#say(t('smallVersion'), true)
        return
      }
      if (await this.#sharpen()) return
      if (!this.#image) this.#say(t('pictureFailed'))
    } catch (error) {
      if (isAborted(error) || signal.aborted) return
      this.#say(t('pictureOffline'))
      const again = button({
        text: t('retry'),
        on: {
          click: () => {
            this.#say(null)
            void this.#showPicture()
          },
        },
      })
      this.#message.append(again)
    } finally {
      this.element.removeAttribute('aria-busy')
    }
  }

  /** Loads the original, if the browser can show it. */
  async #sharpen(): Promise<boolean> {
    const { item } = this
    if (this.#isSharp) return true
    if (item.isVideo || !isPicture(item.mime) || item.size > LARGEST_ORIGINAL) return false
    this.#isSharp = true
    try {
      const blob = await loadOriginal(item, this.#controller.signal)
      this.#isSharp = blob !== null && (await this.#display(blob))
    } catch {
      // The preview stays.
      this.#isSharp = false
    }
    return this.#isSharp
  }
}

export class Viewer {
  readonly #items: readonly Item[]
  readonly #liveVideos: ReadonlyMap<string, Item>
  readonly #events: Events
  readonly #slides = new Map<number, Slide>()
  readonly #title = button({
    class: 'viewer-title',
    attributes: { 'aria-controls': 'info' },
  })
  readonly #titleAction = h('span', { class: 'visually-hidden', text: t('infoShow') })
  readonly #stage = h('div', { class: 'stage' })
  readonly #info = h('section', {
    class: 'info',
    attributes: { id: 'info', 'aria-label': t('info'), tabindex: '-1' },
    properties: { hidden: true },
  })
  readonly #live = button({ class: 'pill live', text: t('live') })
  readonly #zoom = iconButton('zoomIn', t('zoomIn'), () => this.#toggleZoom())
  readonly #previous = iconButton('back', t('previous'), () => this.#go(-1), 'previous')
  readonly #next = iconButton('forward', t('next'), () => this.#go(1), 'next')
  readonly #dialog: HTMLDialogElement
  #index: number

  constructor(
    items: readonly Item[],
    liveVideos: ReadonlyMap<string, Item>,
    index: number,
    events: Events,
  ) {
    this.#items = items
    this.#liveVideos = liveVideos
    this.#index = index
    this.#events = events
    this.#title.addEventListener('click', () => this.#toggleInfo())
    this.#live.addEventListener('click', () => this.#toggleLive())
    const close = iconButton('back', t('close'), () => this.close())
    const saveButton = iconButton('save', t('save'), () => {
      const item = this.#items[this.#index]
      if (item) this.#events.save(item)
    })
    this.#dialog = h(
      'dialog',
      { class: 'viewer', attributes: { 'aria-label': t('position', { i: index + 1, n: items.length }) } },
      h('div', { class: 'viewer-head' }, close, this.#title, this.#zoom, saveButton),
      h('div', { class: 'viewer-body' }, this.#stage, this.#previous, this.#next, this.#live),
      this.#info,
    )
    this.#dialog.addEventListener('keydown', (event) => this.#onKey(event))
    // Escape goes the same way as the back button.
    this.#dialog.addEventListener('cancel', (event) => {
      event.preventDefault()
      this.close()
    })
    this.#dialog.addEventListener('close', () => this.#destroy())
    this.#listen()
    document.body.append(this.#dialog)
    this.#dialog.showModal()
    this.#update()
  }

  /** Goes back in the history, which then calls `dismiss`. */
  close(): void {
    history.back()
  }

  dismiss(): void {
    this.#dialog.close()
  }

  #destroy(): void {
    for (const slide of this.#slides.values()) slide.destroy()
    this.#slides.clear()
    const announcer = this.#dialog.querySelector('#announcer')
    if (announcer) document.body.append(announcer)
    this.#dialog.remove()
    this.#events.close(this.#index)
  }

  get #slide(): Slide | undefined {
    return this.#slides.get(this.#index)
  }

  #go(step: number): void {
    const target = this.#index + step
    if (target < 0 || target >= this.#items.length) return
    this.#slide?.deactivate()
    this.#index = target
    this.#update()
    announce(
      `${t('position', { i: target + 1, n: this.#items.length })}. ${this.#slide?.label() ?? ''}`,
    )
  }

  #update(): void {
    const index = this.#index
    for (const [position, slide] of this.#slides) {
      if (Math.abs(position - index) > 1) {
        slide.destroy()
        this.#slides.delete(position)
      }
    }
    for (const position of [index, index + 1, index - 1]) {
      const item = this.#items[position]
      if (!item || this.#slides.has(position)) continue
      const slide = new Slide(item, this.#liveVideos.get(item.id))
      slide.element.style.setProperty('--position', String(position))
      this.#slides.set(position, slide)
      this.#stage.append(slide.element)
    }
    for (const [position, slide] of this.#slides) slide.element.inert = position !== index
    this.#stage.style.setProperty('--index', String(index))
    this.#stage.style.setProperty('--drag', '0px')
    this.#dialog.setAttribute('aria-label', t('position', { i: index + 1, n: this.#items.length }))
    this.#previous.disabled = index === 0
    this.#next.disabled = index === this.#items.length - 1
    const item = this.#items[index]
    if (!item) return
    this.#zoom.hidden = item.isVideo
    this.#live.hidden = !this.#liveVideos.has(item.id)
    this.#setLive(false)
    this.#showZoom()
    this.#describe(item)
    this.#slide?.activate()
  }

  #describe(item: Item): void {
    this.#title.replaceChildren(
      h('strong', { text: longDate(item) }),
      h('span', { text: clock(item) }),
      this.#titleAction,
    )
    const rows: [string, string][] = [
      [t('file'), item.name],
      [t('size'), formatBytes(item.size)],
    ]
    if (item.width && item.height) rows.push([t('dimensions'), `${item.width} × ${item.height}`])
    if (item.isVideo && item.durationMs !== null) {
      rows.push([t('duration'), duration(item.durationMs)])
    }
    if (item.camera) rows.push([t('camera'), item.camera])
    this.#info.replaceChildren(
      ...(item.caption ? [h('p', { class: 'caption', text: item.caption })] : []),
      h(
        'dl',
        {},
        ...rows.map(([name, value]) =>
          h('div', {}, h('dt', { text: name }), h('dd', { text: value })),
        ),
      ),
    )
  }

  #toggleInfo(isOpen = this.#info.hidden): void {
    this.#info.hidden = !isOpen
    this.#titleAction.textContent = t(isOpen ? 'infoHide' : 'infoShow')
  }

  #toggleLive(): void {
    this.#setLive(this.#slide?.playLive() ?? false)
  }

  #setLive(isPlaying: boolean): void {
    this.#live.replaceChildren(icon(isPlaying ? 'pause' : 'play'), t('live'))
    this.#live.setAttribute('aria-label', t(isPlaying ? 'liveStop' : 'livePlay'))
  }

  #toggleZoom(): void {
    const slide = this.#slide
    if (!slide) return
    slide.view = slide.view.scale > 1 ? RESTING : zoomAt(slide.view, 2.5, { x: 0, y: 0 })
    this.#showZoom()
  }

  #showZoom(): void {
    const isZoomed = (this.#slide?.view.scale ?? 1) > 1
    this.#stage.classList.toggle('is-zoomed', isZoomed)
    this.#zoom.setAttribute('aria-label', t(isZoomed ? 'zoomOut' : 'zoomIn'))
    this.#zoom.replaceChildren(icon(isZoomed ? 'zoomOut' : 'zoomIn'))
  }

  #setView(view: View): void {
    const slide = this.#slide
    if (!slide || slide.item.isVideo) return
    slide.view = view
    this.#showZoom()
  }

  #onKey(event: KeyboardEvent): void {
    if (event.ctrlKey || event.metaKey || event.altKey) return
    const slide = this.#slide
    if (!slide) return
    // Arrows inside of a video move through the video.
    const isInVideo = event.target instanceof HTMLVideoElement
    const { view } = slide
    const step = 120
    const isZoomed = view.scale > 1
    const move = (x: number, y: number) => this.#setView({ ...view, x: view.x + x, y: view.y + y })
    const actions: Record<string, () => void> = {
      ArrowLeft: () => (isZoomed ? move(step, 0) : this.#go(-1)),
      ArrowRight: () => (isZoomed ? move(-step, 0) : this.#go(1)),
      ArrowUp: () => (isZoomed ? move(0, step) : this.#toggleInfo(true)),
      ArrowDown: () => (isZoomed ? move(0, -step) : this.#toggleInfo(false)),
      '+': () => this.#setView(zoomAt(view, view.scale * 1.5, { x: 0, y: 0 })),
      '=': () => this.#setView(zoomAt(view, view.scale * 1.5, { x: 0, y: 0 })),
      '-': () => this.#setView(zoomAt(view, view.scale / 1.5, { x: 0, y: 0 })),
      '0': () => this.#setView(RESTING),
      i: () => this.#toggleInfo(),
    }
    const action = actions[event.key]
    if (!action || (isInVideo && event.key.startsWith('Arrow'))) return
    event.preventDefault()
    action()
  }

  // Touch, pen and mouse

  #listen(): void {
    const stage = this.#stage
    const pointers = new Map<number, { x: number; y: number }>()
    let start = { x: 0, y: 0, time: 0 }
    let direction: 'none' | 'horizontal' | 'vertical' | 'pan' | 'pinch' = 'none'
    let origin: View = RESTING
    let pinch = { distance: 1, x: 0, y: 0 }
    let lastTap = { time: 0, x: 0, y: 0 }

    const local = (event: MouseEvent) => {
      const box = stage.getBoundingClientRect()
      return {
        x: event.clientX - box.left - box.width / 2,
        y: event.clientY - box.top - box.height / 2,
      }
    }
    const middle = () => {
      const [a, b] = [...pointers.values()]
      if (!a || !b) return { distance: 1, x: 0, y: 0 }
      return {
        distance: Math.hypot(a.x - b.x, a.y - b.y) || 1,
        x: (a.x + b.x) / 2,
        y: (a.y + b.y) / 2,
      }
    }
    const isVideoControl = (event: PointerEvent) =>
      event.target instanceof HTMLVideoElement &&
      event.target.controls &&
      (event.pointerType === 'mouse' ||
        event.target.getBoundingClientRect().bottom - event.clientY < VIDEO_CONTROLS)

    stage.addEventListener('pointerdown', (event) => {
      if (event.button !== 0 || isVideoControl(event)) return
      if (event.target instanceof Element && event.target.closest('button')) return
      pointers.set(event.pointerId, local(event))
      origin = this.#slide?.view ?? RESTING
      if (pointers.size === 1) {
        start = { ...local(event), time: event.timeStamp }
        direction = 'none'
      } else {
        direction = 'pinch'
        pinch = middle()
        stage.style.setProperty('--drag', '0px')
      }
    })
    stage.addEventListener('pointermove', (event) => {
      if (!pointers.has(event.pointerId)) return
      const point = local(event)
      pointers.set(event.pointerId, point)
      const [dx, dy] = [point.x - start.x, point.y - start.y]
      if (direction === 'pinch') {
        const now = middle()
        const zoomed = zoomAt(origin, (origin.scale * now.distance) / pinch.distance, pinch)
        this.#setView({ ...zoomed, x: zoomed.x + now.x - pinch.x, y: zoomed.y + now.y - pinch.y })
        return
      }
      if (direction === 'none') {
        if (Math.hypot(dx, dy) < 8) return
        if (origin.scale > 1) direction = 'pan'
        else direction = Math.abs(dx) > Math.abs(dy) ? 'horizontal' : 'vertical'
        // Only now, so that a plain tap still reaches the video.
        stage.setPointerCapture(event.pointerId)
        stage.classList.add('is-dragging')
      }
      if (direction === 'pan') {
        this.#setView({ ...origin, x: origin.x + dx, y: origin.y + dy })
      } else if (direction === 'horizontal') {
        const isAtEdge = dx > 0 ? this.#previous.disabled : this.#next.disabled
        stage.style.setProperty('--drag', `${isAtEdge ? dx / 4 : dx}px`)
      }
    })
    const end = (event: PointerEvent) => {
      if (!pointers.delete(event.pointerId)) return
      const point = local(event)
      const [dx, dy] = [point.x - start.x, point.y - start.y]
      const speed = 1 / Math.max(event.timeStamp - start.time, 1)
      stage.classList.remove('is-dragging')
      stage.style.setProperty('--drag', '0px')
      const isCancelled = event.type === 'pointercancel'
      if (direction === 'horizontal' && !isCancelled) {
        const isFar = Math.abs(dx) > stage.clientWidth / 3 || Math.abs(dx) * speed > 0.4
        if (isFar) this.#go(dx > 0 ? -1 : 1)
      } else if (direction === 'vertical' && !isCancelled && Math.abs(dy) > 50) {
        if (dy < 0) this.#toggleInfo(true)
        else if (this.#info.hidden) this.close()
        else this.#toggleInfo(false)
      } else if (direction === 'none' && !isCancelled) {
        const isDouble =
          event.timeStamp - lastTap.time < 300 &&
          Math.hypot(point.x - lastTap.x, point.y - lastTap.y) < 30
        lastTap = { time: isDouble ? 0 : event.timeStamp, ...point }
        const view = this.#slide?.view ?? RESTING
        if (isDouble) this.#setView(view.scale > 1 ? RESTING : zoomAt(view, 2.5, point))
      }
      // The finger that is left must not make the picture jump.
      const [rest] = pointers.values()
      if (rest) {
        start = { ...rest, time: event.timeStamp }
        origin = this.#slide?.view ?? RESTING
        direction = origin.scale > 1 ? 'pan' : 'none'
      } else {
        direction = 'none'
      }
    }
    stage.addEventListener('pointerup', end)
    stage.addEventListener('pointercancel', end)
    stage.addEventListener(
      'wheel',
      (event) => {
        const view = this.#slide?.view ?? RESTING
        if (event.ctrlKey) {
          event.preventDefault()
          this.#setView(zoomAt(view, view.scale * Math.exp(-event.deltaY / 100), local(event)))
        } else if (view.scale > 1) {
          event.preventDefault()
          this.#setView({ ...view, x: view.x - event.deltaX, y: view.y - event.deltaY })
        }
      },
      { passive: false },
    )
    this.#stage.classList.toggle('is-calm', prefersLessMotion())
    new ResizeObserver(() => {
      if (this.#slide) this.#setView(this.#slide.view)
    }).observe(stage)
  }
}
