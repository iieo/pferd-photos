/** Encrypts and sends the files of guests. It never sees the key of the album. */
import init, { GuestFile, sha256Hex } from '../wasm/photo.js'
import { call, failureFor, json, sleep } from '../lib/api.ts'
import { Failure, isAborted, toFailure } from '../lib/failure.ts'
import { isRecord } from '../lib/item.ts'

export interface UploadJob {
  type: 'upload'
  linkId: string
  owner: string
  token: string
  file: File
  metadata: Record<string, unknown>
  thumbnail: Blob | null
  preview: Blob | null
}

export type ToUploader =
  | UploadJob
  | { type: 'token'; token: string }
  | { type: 'resume' }
  /** Also deletes from the server what was already sent. The worker then ends itself. */
  | { type: 'cancel' }

export type FromUploader =
  | { type: 'progress'; sent: number; total: number }
  /** `until` is set if the server asks to wait. */
  | { type: 'paused'; until: number | null }
  | { type: 'running' }
  | { type: 'token'; refused: string }
  | { type: 'done'; stored: number }
  | { type: 'unsafe' }
  | { type: 'failed'; code: Failure['code'] }

const LONGEST_PAUSE = 30_000
/** Shorter waits need no explanation. */
const SHORT_PAUSE = 5000

const post = (message: FromUploader) => self.postMessage(message)

let token = ''
let onToken: (() => void) | null = null
let onResume: (() => void) | null = null
let total = 1
let finished = 0
let isCancelled = false
let current: XMLHttpRequest | null = null
/** Uploads the server knows, until they belong to a photo. */
let started: string[] = []

function put(path: string, body: Uint8Array): Promise<void> {
  return new Promise((resolve, reject) => {
    // `fetch` cannot tell how much was sent.
    const request = new XMLHttpRequest()
    request.open('PUT', path)
    request.setRequestHeader('authorization', `Bearer ${token}`)
    request.setRequestHeader('x-content-sha256', sha256Hex(body))
    request.setRequestHeader('content-type', 'application/octet-stream')
    request.upload.addEventListener('progress', (event) => {
      post({ type: 'progress', sent: finished + event.loaded, total })
    })
    request.addEventListener('load', () => {
      // A repeated part of a finished upload answers with 409.
      if (request.status < 300 || request.status === 409) resolve()
      else reject(failureFor(request.status, request.getResponseHeader('retry-after')))
    })
    request.addEventListener('error', () => reject(new Failure('offline')))
    request.addEventListener('abort', () => reject(new Failure('aborted')))
    current = request
    request.send(body as Uint8Array<ArrayBuffer>)
  })
}

function pauseFor(ms: number): Promise<void> {
  const resumed = new Promise<void>((resolve) => {
    onResume = resolve
  })
  return Promise.race([sleep(ms), resumed])
}

/** Repeats until it works, or until the server says that it never will. */
async function persist<T>(run: () => Promise<T>): Promise<T> {
  let pause = 1000
  let serverErrors = 0
  for (;;) {
    if (isCancelled) throw new Failure('aborted')
    try {
      const result = await run()
      post({ type: 'running' })
      return result
    } catch (error) {
      const failure = toFailure(error)
      if (failure.code === 'unauthorized') {
        const renewed = new Promise<void>((resolve) => {
          onToken = resolve
        })
        post({ type: 'token', refused: token })
        await renewed
        continue
      }
      if (failure.code === 'rate_limited') {
        // Files go one after the other, so everything waits, whatever `scope` names.
        const wait = Math.max(failure.retryAfter * 1000, 2000)
        if (wait > SHORT_PAUSE) post({ type: 'paused', until: Date.now() + wait })
        await pauseFor(wait)
        continue
      }
      if (failure.code === 'server' && ++serverErrors > 5) throw failure
      if (failure.code !== 'offline' && failure.code !== 'server') throw failure
      if (failure.code === 'offline') post({ type: 'paused', until: null })
      await pauseFor(Math.max(pause, failure.retryAfter * 1000))
      pause = Math.min(pause * 2, LONGEST_PAUSE)
    }
  }
}

async function start(size: number): Promise<{ id: string; partSize: number }> {
  const answer = await persist(() => json('/v1/public/uploads', { token, json: { size } }))
  if (!isRecord(answer)) throw new Failure('server')
  const { upload_id: id, part_size: partSize } = answer
  if (typeof id !== 'string' || typeof partSize !== 'number' || partSize < 1) {
    throw new Failure('server')
  }
  started.push(id)
  return { id, partSize }
}

/** What did not fit into the last part. */
let leftover: Uint8Array | null = null

/** Collects the pieces and sends them in parts of the size the server wants. */
async function send(size: number, pieces: () => Uint8Array | null): Promise<string> {
  const { id, partSize } = await start(size)
  for (let n = 0, offset = 0; offset < size; n++) {
    const part = new Uint8Array(Math.min(partSize, size - offset))
    for (let filled = 0; filled < part.length; ) {
      const rest = leftover ?? pieces()
      if (!rest) throw new Failure('damaged')
      const used = Math.min(rest.length, part.length - filled)
      part.set(rest.subarray(0, used), filled)
      filled += used
      leftover = used < rest.length ? rest.subarray(used) : null
    }
    await persist(() => put(`/v1/public/uploads/${id}/parts/${n}`, part))
    offset += part.length
    finished += part.length
    post({ type: 'progress', sent: finished, total })
  }
  await persist(() => call(`/v1/public/uploads/${id}/complete`, { method: 'POST', token }))
  return id
}

async function upload(job: UploadJob): Promise<void> {
  await init()
  token = job.token
  const guest = new GuestFile(job.linkId, job.owner)
  const reader = new FileReaderSync()
  const read = (offset: number, length: number) =>
    new Uint8Array(reader.readAsArrayBuffer(job.file.slice(offset, offset + length)))
  let writer
  try {
    writer = guest.startOriginal(job.file.size, read)
  } catch {
    // Without a complete search the location could still be in there.
    throw new Failure('damaged')
  }
  // Damaged or not understood completely. Encrypting it would fail as well.
  if (guest.hasLocationTrack) {
    post({ type: 'unsafe' })
    return
  }
  const small: { kind: string; stored: Uint8Array }[] = []
  for (const [kind, blob] of [
    ['thumbnail', job.thumbnail],
    ['preview', job.preview],
  ] as const) {
    if (!blob) continue
    const plain = new Uint8Array(await blob.arrayBuffer())
    small.push({ kind, stored: guest.encryptPicture(kind, plain) })
  }
  total = small.reduce((sum, { stored }) => sum + stored.length, writer.storedSize)

  let header: Uint8Array | null = writer.header
  const blobs = [
    {
      kind: 'original',
      upload_id: await send(writer.storedSize, () => {
        if (header) {
          const first = header
          header = null
          return first
        }
        const [from = 0, to = 0] = writer.nextRange()
        return from === to ? null : writer.encrypt(read(from, to - from))
      }),
    },
  ]
  for (const { kind, stored } of small) {
    let rest: Uint8Array | null = stored
    const upload_id = await send(stored.length, () => {
      const piece = rest
      rest = null
      return piece
    })
    blobs.push({ kind, upload_id })
  }
  const sealed_metadata = guest.sealMetadata(JSON.stringify(job.metadata))
  const item = { id: guest.id, guest_key: guest.guestKey, sealed_metadata, blobs }
  await persist(() => call('/v1/public/inbox', { token, json: item }))
  started = []
  post({ type: 'done', stored: total })
}

/** What is not deleted here takes up space of the link for a week. */
async function cleanUp(): Promise<void> {
  const ids = started
  started = []
  for (const id of ids) {
    for (let attempt = 0; attempt < 8; attempt++) {
      try {
        await call(`/v1/public/uploads/${id}`, { method: 'DELETE', token })
        break
      } catch (error) {
        const { code, retryAfter } = toFailure(error)
        // Either it is gone already, or this link may not do anything any more.
        if (!['offline', 'server', 'rate_limited'].includes(code)) break
        await sleep(Math.max(1000 * 2 ** attempt, retryAfter * 1000))
      }
    }
  }
}

async function execute(job: UploadJob): Promise<void> {
  try {
    await upload(job)
  } catch (error) {
    if (!isAborted(error)) post({ type: 'failed', code: toFailure(error).code })
  }
  await cleanUp()
  self.close()
}

self.addEventListener('message', (event: MessageEvent<ToUploader>) => {
  const message = event.data
  if (message.type === 'token') {
    token = message.token
    onToken?.()
  } else if (message.type === 'resume') {
    onResume?.()
  } else if (message.type === 'cancel') {
    isCancelled = true
    current?.abort()
    onResume?.()
    onToken?.()
  } else {
    void execute(message)
  }
})
