/** A slow or broken connection, or a server that lies. Playwright cannot do this for workers in all browsers. */
import { createServer, request } from 'node:http'
import type { AddressInfo } from 'node:net'
import { Transform } from 'node:stream'
import { text } from 'node:stream/consumers'

type Json = Record<string, unknown>
interface Refusal {
  status: number
  headers?: Record<string, string>
  error?: Json
}

export interface Network {
  /** The same address, but through this connection. */
  through: (url: string) => string
  /** Bytes of files that the browser has received. */
  received: number
  delay: number
  /** Bytes per second that all files share. */
  rate: number
  /** Paths for which the connection breaks. */
  broken: RegExp | null
  dropped: number
  /** Changes the answers in JSON. */
  rewrite: ((path: string, body: Json) => void) | null
  /** Answers instead of the server. */
  refuse: ((path: string, method: string) => Refusal | null) | null
  /** Method and path of everything that arrived. */
  log: string[]
  close: () => void
}

export async function makeNetwork(): Promise<Network> {
  const target = new URL(process.env['PHOTOS_TEST_URL'] ?? '')
  let isFree = 0
  const server = createServer((incoming, outgoing) => {
    const path = incoming.url ?? '/'
    if (network.broken?.test(path)) {
      network.dropped++
      incoming.socket.destroy()
      return
    }
    network.log.push(`${incoming.method} ${path}`)
    const refusal = network.refuse?.(path, incoming.method ?? 'GET')
    if (refusal) {
      incoming.resume()
      incoming.on('end', () => {
        outgoing.writeHead(refusal.status, {
          'content-type': 'application/json',
          ...refusal.headers,
        })
        outgoing.end(JSON.stringify({ error: refusal.error ?? {} }))
      })
      return
    }
    const forward = () => {
      const { method, headers } = incoming
      const options = { host: target.hostname, port: target.port, path, method, headers }
      const onward = request(options, (answer) => {
        const isJson = answer.headers['content-type']?.startsWith('application/json')
        if (network.rewrite && isJson) {
          const { rewrite } = network
          void (async () => {
            const body = JSON.parse(await text(answer)) as Json
            rewrite(path, body)
            const changed = JSON.stringify(body)
            const length = String(Buffer.byteLength(changed))
            outgoing.writeHead(answer.statusCode ?? 502, {
              ...answer.headers,
              'content-length': length,
            })
            outgoing.end(changed)
          })()
          return
        }
        outgoing.writeHead(answer.statusCode ?? 502, answer.headers)
        if (path.includes('/blobs/')) {
          const paced = new Transform({
            transform: (chunk: Buffer, _, done) => {
              isFree = Math.max(isFree, Date.now()) + (chunk.length / network.rate) * 1000
              setTimeout(() => {
                network.received += chunk.length
                done(null, chunk)
              }, isFree - Date.now())
            },
          })
          outgoing.on('close', () => paced.destroy())
          answer.pipe(paced).pipe(outgoing)
        } else {
          answer.pipe(outgoing)
        }
      })
      onward.on('error', () => outgoing.destroy())
      outgoing.on('close', () => onward.destroy())
      incoming.pipe(onward)
    }
    if (path.includes('/blobs/original')) setTimeout(forward, network.delay)
    else forward()
  })
  await new Promise<void>((resolve) => server.listen(0, 'localhost', resolve))
  const { port } = server.address() as AddressInfo
  const network: Network = {
    through: (url) => url.replace(target.host, `localhost:${port}`),
    received: 0,
    delay: 0,
    rate: Infinity,
    broken: null,
    dropped: 0,
    rewrite: null,
    refuse: null,
    log: [],
    close: () => {
      server.close()
      server.closeAllConnections()
    },
  }
  return network
}
