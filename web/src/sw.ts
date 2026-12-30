/// <reference lib="webworker" />
/** Lets the browser read decrypted files piece by piece, for seeking in videos and for large
 * downloads. The page decrypts. This worker has no keys, stores nothing and leaves every
 * other request alone. */
import type { OpenStream, ToPage, ToWorker } from './lib/stream-messages.ts'

declare const self: ServiceWorkerGlobalScope

/** Also in `lib/stream.ts`. */
const STREAM_PATH = '/s/stream/'
const SHOWN = new Set(['video/mp4', 'video/quicktime', 'video/webm'])
const PASSED = ['content-length', 'content-range', 'content-disposition']
const PATIENCE = 10_000

self.addEventListener('install', () => void self.skipWaiting())
self.addEventListener('activate', (event) => event.waitUntil(self.clients.claim()))
self.addEventListener('message', (event) => {
  // "awake" needs no answer, the message alone keeps this worker running.
  if (event.data === 'claim') event.waitUntil(self.clients.claim())
})

self.addEventListener('fetch', (event) => {
  const url = new URL(event.request.url)
  if (url.origin !== self.location.origin || !url.pathname.startsWith(STREAM_PATH)) return
  const id = url.pathname.slice(STREAM_PATH.length)
  event.respondWith(answer(id, event.request))
})

const notFound = () => new Response(null, { status: 404 })

async function answer(id: string, request: Request): Promise<Response> {
  const range = request.headers.get('range')
  if (!/^[0-9a-f]{32}$/.test(id)) return notFound()
  const pages = await self.clients.matchAll({ type: 'window' })
  // Only the page that made up the random ID answers.
  return new Promise((resolve) => {
    let isOpen = true
    const ports: MessagePort[] = []
    const finish = (response: Response, used?: MessagePort) => {
      if (!isOpen) return
      isOpen = false
      clearTimeout(timer)
      for (const port of ports) if (port !== used) port.close()
      resolve(response)
    }
    const timer = setTimeout(() => finish(notFound()), PATIENCE)
    if (pages.length === 0) finish(notFound())
    for (const page of pages) {
      const { port1, port2 } = new MessageChannel()
      ports.push(port1)
      port1.addEventListener(
        'message',
        (event: MessageEvent<ToWorker>) => {
          if (event.data.type === 'head') finish(respond(event.data, port1, request.signal), port1)
        },
        { once: true },
      )
      port1.start()
      page.postMessage({ type: 'open-stream', id, range } satisfies OpenStream, [port2])
    }
  })
}

function respond(
  head: ToWorker & { type: 'head' },
  port: MessagePort,
  signal: AbortSignal,
): Response {
  const headers = new Headers({
    'accept-ranges': 'bytes',
    'cache-control': 'no-store',
    'content-security-policy': "default-src 'none'; sandbox",
    'cross-origin-resource-policy': 'same-origin',
    'x-content-type-options': 'nosniff',
  })
  for (const name of PASSED) {
    const value = head.headers[name]
    if (value !== undefined) headers.set(name, value)
  }
  const type = head.headers['content-type'] ?? ''
  const isShown = SHOWN.has(type) && !headers.has('content-disposition')
  headers.set('content-type', isShown ? type : 'application/octet-stream')
  if (!isShown && !headers.has('content-disposition')) {
    headers.set('content-disposition', 'attachment')
  }
  if (head.status !== 200 && head.status !== 206) {
    port.close()
    return new Response(null, { status: head.status, headers })
  }
  const send = (message: ToPage) => port.postMessage(message)
  // Not every browser also cancels the body then.
  signal.addEventListener('abort', () => send({ type: 'cancel' }), { once: true })
  let deliver: ((message: ToWorker) => void) | null = null
  port.addEventListener('message', (event: MessageEvent<ToWorker>) => deliver?.(event.data))
  const body = new ReadableStream<Uint8Array>(
    {
      pull: (controller) =>
        new Promise((resolve) => {
          deliver = (message) => {
            deliver = null
            if (message.type === 'chunk') {
              controller.enqueue(message.bytes)
            } else {
              port.close()
              if (message.type === 'end') controller.close()
              else controller.error(new Error('stopped'))
            }
            resolve()
          }
          send({ type: 'pull' })
        }),
      cancel: () => {
        send({ type: 'cancel' })
        port.close()
      },
    },
    { highWaterMark: 0 },
  )
  return new Response(body, { status: head.status, headers })
}
