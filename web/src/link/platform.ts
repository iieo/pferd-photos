import type { Limits } from './packs.ts'

export type Phone = 'ios' | 'android'

function phone(): Phone | null {
  const { userAgent, maxTouchPoints } = navigator
  if (/iPhone|iPad|iPod/.test(userAgent)) return 'ios'
  // An iPad calls itself a Mac.
  if (/Macintosh/.test(userAgent) && maxTouchPoints > 1) return 'ios'
  return /Android/.test(userAgent) ? 'android' : null
}

/** Chrome on Android refuses more than ten files or 50 MB. */
const LIMITS: Record<Phone, Limits> = {
  ios: { files: 20, bytes: 200e6 },
  android: { files: 10, bytes: 50e6 },
}

export interface Sharing {
  phone: Phone
  limits: Limits
}

/** Set if photos can be handed to the photo library of the phone. */
export function sharing(): Sharing | null {
  const found = phone()
  if (!found || typeof navigator.canShare !== 'function') return null
  const example = new File([new Uint8Array([0xff, 0xd8, 0xff])], 'a.jpg', { type: 'image/jpeg' })
  return navigator.canShare({ files: [example] }) ? { phone: found, limits: LIMITS[found] } : null
}
