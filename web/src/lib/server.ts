import { json } from './api.ts'
import { isRecord } from './item.ts'

export interface ServerInfo {
  name: string
  sourceUrl: string | null
  imprintUrl: string | null
  privacyUrl: string | null
}

/** Only addresses that a browser opens as a page. */
export function webAddress(value: unknown): string | null {
  if (typeof value !== 'string' || !URL.canParse(value)) return null
  const { protocol, href } = new URL(value)
  return protocol === 'https:' || protocol === 'http:' ? href : null
}

export async function serverInfo(): Promise<ServerInfo | null> {
  try {
    const answer = await json('/v1/server')
    if (!isRecord(answer)) return null
    const { name } = answer
    return {
      name: typeof name === 'string' ? name.slice(0, 100) : '',
      sourceUrl: webAddress(answer['source_url']),
      imprintUrl: webAddress(answer['imprint_url']),
      privacyUrl: webAddress(answer['privacy_url']),
    }
  } catch {
    // Nothing here is needed to see the photos.
    return null
  }
}
