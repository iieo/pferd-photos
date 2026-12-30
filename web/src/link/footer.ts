import { h } from '../lib/dom.ts'
import { t } from '../lib/i18n.ts'
import type { ServerInfo } from '../lib/server.ts'

export function showFooter(footer: HTMLElement, info: ServerInfo | null): void {
  const links: [string, string | null | undefined][] = [
    [t('imprint'), info?.imprintUrl],
    [t('privacy'), info?.privacyUrl],
    [t('source'), info?.sourceUrl],
    [t('licenses'), '/s/licenses.txt'],
  ]
  footer.replaceChildren(
    h(
      'nav',
      { attributes: { 'aria-label': t('footer') } },
      ...links.map(
        ([text, href]) =>
          href && h('a', { text, properties: { href, target: '_blank', rel: 'noopener noreferrer' } }),
      ),
    ),
  )
}
