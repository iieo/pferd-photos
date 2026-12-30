import { locale } from './i18n.ts'

export interface Moment {
  takenAt: number
  tzOffset: number | null
}

/** The time on the clock where the photo was taken, as if it was UTC. */
function local({ takenAt, tzOffset }: Moment): Date {
  const offset = tzOffset ?? -new Date(takenAt).getTimezoneOffset()
  return new Date(takenAt + offset * 60_000)
}

export const dayKey = (moment: Moment) => local(moment).toISOString().slice(0, -14)

const formats = new Map<string, Intl.DateTimeFormat>()
function format(moment: Moment, options: Intl.DateTimeFormatOptions): string {
  const key = JSON.stringify(options)
  let found = formats.get(key)
  if (!found) {
    found = new Intl.DateTimeFormat(locale, { ...options, timeZone: 'UTC' })
    formats.set(key, found)
  }
  return found.format(local(moment))
}

/** The year only appears if it is not the current one. */
export function dayTitle(moment: Moment, now = new Date()): string {
  const isThisYear = local(moment).getUTCFullYear() === now.getFullYear()
  return format(moment, {
    weekday: 'long',
    day: 'numeric',
    month: 'long',
    ...(isThisYear ? {} : { year: 'numeric' }),
  })
}

export const longDate = (moment: Moment) =>
  format(moment, { day: 'numeric', month: 'long', year: 'numeric' })

export const clock = (moment: Moment) => format(moment, { hour: 'numeric', minute: '2-digit' })

export const dateAndTime = (moment: Moment) => `${longDate(moment)}, ${clock(moment)}`

export function duration(ms: number): string {
  const seconds = Math.round(ms / 1000)
  const two = (value: number) => String(value).padStart(2, '0')
  const hours = Math.floor(seconds / 3600)
  const minutes = Math.floor(seconds / 60) % 60
  return hours > 0
    ? `${hours}:${two(minutes)}:${two(seconds % 60)}`
    : `${minutes}:${two(seconds % 60)}`
}
