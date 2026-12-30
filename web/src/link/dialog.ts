import { h, iconButton } from '../lib/dom.ts'
import { t } from '../lib/i18n.ts'

export const closeButton = () => {
  const element = iconButton('close', t('close'), () => element.closest('dialog')?.close())
  return element
}

/** A modal dialog that is removed again when it closes. */
export function openDialog(
  content: HTMLElement,
  labelledBy: string,
  onClose: () => void = () => {},
  isBusy: () => boolean = () => false,
): HTMLDialogElement {
  const dialog = h('dialog', { attributes: { 'aria-labelledby': labelledBy } }, content)
  let isPressedOutside = false
  // The dialog fills its box completely, so everything else is the backdrop.
  dialog.addEventListener('pointerdown', (event) => {
    isPressedOutside = event.target === dialog
  })
  dialog.addEventListener('click', (event) => {
    if (isPressedOutside && event.target === dialog && !isBusy()) dialog.close()
  })
  dialog.addEventListener('close', () => {
    onClose()
    // The announcer may have moved in here.
    const announcer = dialog.querySelector('#announcer')
    if (announcer) document.body.append(announcer)
    dialog.remove()
  })
  document.body.append(dialog)
  dialog.showModal()
  return dialog
}
