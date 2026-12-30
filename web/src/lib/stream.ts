/** The other side of the service worker: decrypts what it asks for. */
import { attachment } from './names.ts'
import { parseRange } from './range.ts'
import type { OpenStream, ToPage, ToWorker } from './stream-messages.ts'

/** Also in `sw.ts`, which has to be a single file. */
const STREAM_PATH = '/s/stream/'

export interface StreamSource {
  /** Unknown for a ZIP whose size cannot be predicted. */
  size: number | null
  type: string
  /** Set for downloads. */
  name?: string
  /** The most that one answer to a request for a part contains. */
  piece?: number
  read: (start: number, end: number, signal: AbortSignal) => AsyncIterable<Uint8Array>
  onEnd?: (result: 'done' | 'cancelled' | 'failed') => void
}

export interface Stream {
  url: string
  close: () => void
}

const sources = new Map<string, StreamSource>()
let awake: ReturnType<typeof setInterval> | undefined

function randomId(): string {
  const bytes = crypto.getRandomValues(new Uint8Array(16))
  return Array.from(bytes, (byte) => byte.toString(16).padStart(2, '0')).join('')
}

export function openStream(source: StreamSource): Stream {
  const id = randomId()
  sources.set(id, source)
  awake ??= setInterval(() => navigator.serviceWorker.controller?.postMessage('awake'), 10_000)
  return {
    url: STREAM_PATH + id,
    close: () => {
      sources.delete(id)
      if (sources.size === 0) {
        clearInterval(awake)
        awake = undefined
      }
    },
  }
}

function answer(port: MessagePort, source: StreamSource, range: string | null): void {
  const post = (message: ToWorker, transfer: Transferable[] = []) =>
    port.postMessage(message, transfer)
  const { size } = source
  const part = size === null ? { start: 0, end: 0, partial: false } : parseRange(range, size)
  const headers: Record<string, string> = { 'content-type': source.type }
  if (source.name !== undefined) headers['content-disposition'] = attachment(source.name)
  if (!part) {
    post({ type: 'head', status: 416, headers: { 'content-range': `bytes */${size}` } })
    return
  }
  // Browsers that jump ask again, but some first read an answer to its end.
  if (part.partial && source.piece) part.end = Math.min(part.end, part.start + source.piece)
  if (size !== null) headers['content-length'] = String(part.end - part.start)
  if (part.partial) headers['content-range'] = `bytes ${part.start}-${part.end - 1}/${size}`

  const controller = new AbortController()
  const chunks = source.read(part.start, part.end, controller.signal)[Symbol.asyncIterator]()
  const finish = (result: 'done' | 'cancelled' | 'failed') => {
    port.close()
    controller.abort()
    void chunks.return?.().catch(() => {})
    source.onEnd?.(result)
  }
  port.addEventListener('message', (event: MessageEvent<ToPage>) => {
    if (event.data.type === 'cancel') {
      finish('cancelled')
      return
    }
    void (async () => {
      try {
        const { value, done } = await chunks.next()
        if (done) {
          post({ type: 'end' })
          finish('done')
        } else {
          post({ type: 'chunk', bytes: value }, [value.buffer as ArrayBuffer])
        }
      } catch {
        post({ type: 'error' })
        finish('failed')
      }
    })()
  })
  port.start()
  post({ type: 'head', status: part.partial ? 206 : 200, headers })
}

const timeout = (ms: number) => new Promise<never>((_, reject) => setTimeout(reject, ms))

async function start(): Promise<boolean> {
  if (!('serviceWorker' in navigator)) return false
  const container = navigator.serviceWorker
  container.addEventListener('message', (event: MessageEvent<OpenStream>) => {
    const { data, ports } = event
    const source = data?.type === 'open-stream' ? sources.get(data.id) : undefined
    if (source && ports[0]) answer(ports[0], source, data.range)
  })
  container.startMessages()
  try {
    await container.register('/s/sw.js', { scope: '/s/', updateViaCache: 'none' })
    const registration = await Promise.race([container.ready, timeout(8000)])
    if (!container.controller) {
      const controlled = new Promise((resolve) => {
        container.addEventListener('controllerchange', resolve, { once: true })
      })
      // After a forced reload the page has to be taken over again.
      registration.active?.postMessage('claim')
      if (!container.controller) await Promise.race([controlled, timeout(4000)])
    }
    return container.controller !== null
  } catch {
    // For example in a private window of Firefox.
    return false
  }
}

let started: Promise<boolean> | null = null
/** Whether files can be streamed. Starts the service worker with the first call. */
export const canStream = (): Promise<boolean> => (started ??= start())
