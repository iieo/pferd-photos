/** From the service worker to the page, over a channel per request. */
export type ToPage = { type: 'pull' } | { type: 'cancel' }

export type ToWorker =
  | { type: 'head'; status: number; headers: Record<string, string> }
  | { type: 'chunk'; bytes: Uint8Array }
  | { type: 'end' }
  | { type: 'error' }

export interface OpenStream {
  type: 'open-stream'
  id: string
  range: string | null
}
