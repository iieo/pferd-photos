type Child = Node | string | null | undefined | false

interface Options<T extends HTMLElement> {
  class?: string
  text?: string
  attributes?: Record<string, string>
  properties?: Partial<T>
  on?: { [Name in keyof HTMLElementEventMap]?: (event: HTMLElementEventMap[Name]) => void }
}

/** Creates an element. There is no way to pass HTML, on purpose. */
export function h<Tag extends keyof HTMLElementTagNameMap>(
  tag: Tag,
  options: Options<HTMLElementTagNameMap[Tag]> = {},
  ...children: Child[]
): HTMLElementTagNameMap[Tag] {
  const element = document.createElement(tag)
  if (options.class) element.className = options.class
  if (options.text !== undefined) element.textContent = options.text
  for (const [name, value] of Object.entries(options.attributes ?? {})) {
    element.setAttribute(name, value)
  }
  Object.assign(element, options.properties)
  for (const [name, listener] of Object.entries(options.on ?? {})) {
    element.addEventListener(name, listener as EventListener)
  }
  element.append(...children.filter((child): child is Node | string => Boolean(child)))
  return element
}

const ICONS = {
  back: ['m15 5-7 7 7 7'],
  forward: ['m9 5 7 7-7 7'],
  close: ['M6 6l12 12M18 6 6 18'],
  check: ['m6.5 12.5 3.7 3.7 7.3-8'],
  save: ['M12 4v11m-4.5-4.5L12 15l4.5-4.5', 'M5 19.5h14'],
  add: ['M12 5v14M5 12h14'],
  play: ['M8 5.5v13l10.5-6.5z'],
  pause: ['M8.5 6v12M15.5 6v12'],
  zoomIn: ['M10.5 4.5a6 6 0 1 1 0 12 6 6 0 0 1 0-12ZM15 15l5 5M10.5 8v5M8 10.5h5'],
  zoomOut: ['M10.5 4.5a6 6 0 1 1 0 12 6 6 0 0 1 0-12ZM15 15l5 5M8 10.5h5'],
  picture: ['M6 5h12a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V7a2 2 0 0 1 2-2Z', 'm4.5 16.5 4.5-4 3.5 3 2.5-2 4.5 3.5'],
}

export function icon(name: keyof typeof ICONS): SVGSVGElement {
  const space = 'http://www.w3.org/2000/svg'
  const svg = document.createElementNS(space, 'svg')
  svg.setAttribute('viewBox', '0 0 24 24')
  svg.setAttribute('aria-hidden', 'true')
  svg.classList.add('icon')
  for (const d of ICONS[name]) {
    const path = document.createElementNS(space, 'path')
    path.setAttribute('d', d)
    svg.append(path)
  }
  return svg
}

export const button = (
  options: Options<HTMLButtonElement>,
  ...children: Child[]
): HTMLButtonElement =>
  h('button', { ...options, properties: { type: 'button', ...options.properties } }, ...children)

export const iconButton = (
  name: keyof typeof ICONS,
  label: string,
  onClick: () => void,
  className = '',
) =>
  button(
    {
      class: `icon-button ${className}`.trim(),
      attributes: { 'aria-label': label },
      on: { click: onClick },
    },
    icon(name),
  )

/** Says something to screen readers without showing it. */
export function announce(text: string): void {
  let region = document.querySelector<HTMLElement>('#announcer')
  if (!region) {
    region = h('div', {
      class: 'visually-hidden',
      attributes: { id: 'announcer', role: 'status' },
    })
    document.body.append(region)
  }
  // While a dialog is open, everything outside of it is hidden from screen readers.
  const dialogs = document.querySelectorAll('dialog[open]')
  const home = dialogs[dialogs.length - 1] ?? document.body
  if (region.parentElement !== home) home.append(region)
  region.textContent = text
}

export const prefersLessMotion = () => matchMedia('(prefers-reduced-motion: reduce)').matches
