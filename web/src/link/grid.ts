import { dateAndTime, dayKey, dayTitle, duration } from '../lib/dates.ts'
import { button, h, icon } from '../lib/dom.ts'
import { type FailureCode, toFailure } from '../lib/failure.ts'
import { t } from '../lib/i18n.ts'
import { type Item, averageColor } from '../lib/item.ts'
import { forget, thumbnail } from './thumbnails.ts'

/** Divisible by every number of columns in the stylesheet, so that rows stay full across the
 * borders of blocks. The browser skips the layout of blocks that are far away. */
const BLOCK = 120

interface Tile {
  item: Item
  index: number
  element: HTMLButtonElement
  day: Day
  url: string | null
  isNear: boolean
}

interface Day {
  title: string
  tiles: Tile[]
  toggle: HTMLButtonElement
}

export interface GridEvents {
  open: (index: number) => void
  selection: (items: Item[], isSelecting: boolean) => void
  /** Null as soon as pictures arrive again. */
  problem: (code: FailureCode | null) => void
}

export class Grid {
  readonly element = h('div', { class: 'grid' })
  readonly #items: readonly Item[]
  readonly #events: GridEvents
  readonly #tiles: Tile[] = []
  readonly #days: Day[] = []
  readonly #byElement = new WeakMap<Element, Tile>()
  readonly #selected = new Set<string>()
  readonly #near: IntersectionObserver
  #isSelecting = false
  #anchor = 0
  #current = 0

  constructor(items: readonly Item[], events: GridEvents) {
    this.#items = items
    this.#events = events
    this.#near = new IntersectionObserver((entries) => this.#onVisibility(entries), {
      rootMargin: '800px 0px',
    })
    this.#build()
    this.element.addEventListener('click', (event) => this.#onClick(event))
    this.element.addEventListener('keydown', (event) => this.#onKey(event))
    this.element.addEventListener('focusin', (event) => {
      const tile = this.#tileOf(event.target)
      if (tile) this.#setCurrent(tile.index)
    })
  }

  get isSelecting(): boolean {
    return this.#isSelecting
  }

  get selection(): Item[] {
    return this.#items.filter((item) => this.#selected.has(item.id))
  }

  setSelecting(isSelecting: boolean): void {
    this.#isSelecting = isSelecting
    if (!isSelecting) this.#selected.clear()
    this.element.classList.toggle('is-selecting', isSelecting)
    for (const day of this.#days) this.#refresh(day)
    this.#events.selection(this.selection, isSelecting)
  }

  focus(index: number): void {
    const tile = this.#tiles[index]
    if (!tile) return
    tile.element.scrollIntoView({ block: 'nearest' })
    tile.element.focus({ preventScroll: true })
  }

  /** Tries again for pictures that failed while there was no connection. */
  reload(): void {
    for (const tile of this.#tiles) if (tile.isNear && !tile.url) void this.#show(tile)
  }

  #build(): void {
    const groups: { key: string; items: Item[] }[] = []
    for (const item of this.#items) {
      const key = dayKey(item)
      const last = groups[groups.length - 1]
      if (last?.key === key) last.items.push(item)
      else groups.push({ key, items: [item] })
    }
    for (const { key, items } of groups) {
      const [first] = items
      if (first) this.#addDay(`day-${key}`, dayTitle(first), items)
    }
  }

  #addDay(id: string, title: string, items: Item[]): void {
    const toggle = button(
      { class: 'check', attributes: { 'aria-label': t('selectDay', { day: title }) } },
      icon('check'),
    )
    const day: Day = { title, tiles: [], toggle }
    toggle.addEventListener('click', () => this.#toggleDay(day))
    const section = h(
      'section',
      { attributes: { 'aria-labelledby': id } },
      h('div', { class: 'day' }, h('h2', { text: title, attributes: { id } }), toggle),
    )
    for (let start = 0; start < items.length; start += BLOCK) {
      const part = items.slice(start, start + BLOCK)
      const block = h('div', { class: 'block' })
      block.style.setProperty('--count', String(part.length))
      for (const item of part) block.append(this.#addTile(item, day))
      section.append(block)
    }
    this.#days.push(day)
    this.element.append(section)
    this.#refresh(day)
  }

  #addTile(item: Item, day: Day): HTMLElement {
    const index = this.#tiles.length
    const label = [t(item.isVideo ? 'video' : 'photo'), dateAndTime(item)]
    if (item.live) label.push(t('live'))
    if (item.isVideo && item.durationMs !== null) label.push(duration(item.durationMs))
    const element = button({
      class: 'tile',
      attributes: { 'aria-label': label.join(', ') },
      properties: { tabIndex: index === 0 ? 0 : -1 },
    })
    const color = item.tiny && averageColor(item.tiny)
    if (color) element.style.backgroundColor = color
    if (item.isVideo) {
      const time = item.durationMs === null ? t('video') : duration(item.durationMs)
      element.append(h('span', { class: 'badge', text: time }))
    } else if (item.live) {
      element.append(h('span', { class: 'badge', text: t('live') }))
    }
    element.append(h('span', { class: 'check' }, icon('check')))
    const tile: Tile = { item, index, element, day, url: null, isNear: false }
    this.#tiles.push(tile)
    day.tiles.push(tile)
    this.#byElement.set(element, tile)
    this.#near.observe(element)
    return element
  }

  #tileOf(target: EventTarget | null): Tile | undefined {
    const element = target instanceof Element ? target.closest('.tile') : null
    return element ? this.#byElement.get(element) : undefined
  }

  #onVisibility(entries: IntersectionObserverEntry[]): void {
    for (const entry of entries) {
      const tile = this.#byElement.get(entry.target)
      if (!tile || tile.isNear === entry.isIntersecting) continue
      tile.isNear = entry.isIntersecting
      if (tile.isNear) {
        void this.#show(tile)
      } else {
        forget(tile.item)
        tile.element.querySelector('img')?.remove()
        if (tile.url) URL.revokeObjectURL(tile.url)
        tile.url = null
      }
    }
  }

  async #show(tile: Tile): Promise<void> {
    let blob: Blob | null = null
    try {
      blob = await thumbnail(tile.item)
      this.#events.problem(null)
    } catch (error) {
      const { code } = toFailure(error)
      if (code === 'aborted') {
        // Came back into view while the request was being cancelled.
        if (tile.isNear) setTimeout(() => tile.isNear && !tile.url && void this.#show(tile), 50)
        return
      }
      this.#events.problem(code)
    }
    if (!tile.isNear || tile.url) return
    const { element } = tile
    if (!blob) {
      if (!element.querySelector('.placeholder')) {
        const symbol = icon(tile.item.isVideo ? 'play' : 'picture')
        element.prepend(h('span', { class: 'placeholder' }, symbol))
      }
      return
    }
    element.querySelector('.placeholder')?.remove()
    tile.url = URL.createObjectURL(blob)
    element.prepend(
      h('img', { properties: { src: tile.url, alt: '', decoding: 'async', draggable: false } }),
    )
  }

  #onClick(event: MouseEvent): void {
    const tile = this.#tileOf(event.target)
    if (!tile) return
    if (this.#isSelecting) this.#toggle(tile, event.shiftKey)
    else this.#events.open(tile.index)
  }

  #toggle(tile: Tile, isRange: boolean): void {
    const isOn = !this.#selected.has(tile.item.id)
    const from = isRange ? Math.min(this.#anchor, tile.index) : tile.index
    const to = isRange ? Math.max(this.#anchor, tile.index) : tile.index
    const changed = this.#tiles.slice(from, to + 1)
    for (const { item } of changed) {
      if (isOn || isRange) this.#selected.add(item.id)
      else this.#selected.delete(item.id)
    }
    this.#anchor = tile.index
    for (const day of new Set(changed.map((entry) => entry.day))) this.#refresh(day)
    this.#events.selection(this.selection, true)
  }

  #toggleDay(day: Day): void {
    const isFull = this.#isFull(day)
    if (!this.#isSelecting) {
      this.#isSelecting = true
      this.element.classList.add('is-selecting')
      for (const other of this.#days) if (other !== day) this.#refresh(other)
    }
    for (const { item } of day.tiles) {
      if (isFull) this.#selected.delete(item.id)
      else this.#selected.add(item.id)
    }
    this.#refresh(day)
    this.#events.selection(this.selection, true)
  }

  #isFull(day: Day): boolean {
    return day.tiles.every((tile) => this.#selected.has(tile.item.id))
  }

  #refresh(day: Day): void {
    day.toggle.setAttribute('aria-pressed', String(this.#isFull(day)))
    for (const { element, item } of day.tiles) {
      if (this.#isSelecting) {
        element.setAttribute('aria-pressed', String(this.#selected.has(item.id)))
      } else {
        element.removeAttribute('aria-pressed')
      }
    }
  }

  #setCurrent(index: number): void {
    const old = this.#tiles[this.#current]
    if (old) old.element.tabIndex = -1
    this.#current = index
    const tile = this.#tiles[index]
    if (tile) tile.element.tabIndex = 0
  }

  #onKey(event: KeyboardEvent): void {
    const tile = this.#tileOf(event.target)
    if (!tile || event.ctrlKey || event.metaKey || event.altKey) return
    const last = this.#tiles.length - 1
    let target: number
    switch (event.key) {
      case 'ArrowRight':
        target = Math.min(tile.index + 1, last)
        break
      case 'ArrowLeft':
        target = Math.max(tile.index - 1, 0)
        break
      case 'ArrowDown':
      case 'ArrowUp':
        target = this.#vertical(tile, event.key === 'ArrowDown' ? 1 : -1)
        break
      case 'Home':
        target = 0
        break
      case 'End':
        target = last
        break
      default:
        return
    }
    event.preventDefault()
    this.focus(target)
  }

  /** Same column in the next row, also across days, whose last row may be shorter. */
  #vertical(tile: Tile, direction: 1 | -1): number {
    const block = tile.element.parentElement
    const columns = block ? getComputedStyle(block).gridTemplateColumns.split(' ').length : 1
    const { tiles } = tile.day
    const first = tiles[0]?.index ?? 0
    const column = (tile.index - first) % columns
    const row = Math.floor((tile.index - first) / columns)
    const lastRow = Math.floor((tiles.length - 1) / columns)
    const inRow = (day: Day, wantedRow: number) => {
      const position = Math.min(wantedRow * columns + column, day.tiles.length - 1)
      return day.tiles[position]?.index ?? tile.index
    }
    if (row + direction >= 0 && row + direction <= lastRow) return inRow(tile.day, row + direction)
    const other = this.#days[this.#days.indexOf(tile.day) + direction]
    if (!other) return tile.index
    return inRow(other, direction === 1 ? 0 : Math.floor((other.tiles.length - 1) / columns))
  }
}
