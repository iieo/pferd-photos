/** Holds the keys. The page only gets decrypted content, never a key. */
import init, {
  type Album,
  type AlbumFile,
  type BlobReader,
  Link,
  Television,
  headerLength,
} from '../wasm/photo.js'
import { bytes, call, json, retry } from './api.ts'
import { Failure, toFailure } from './failure.ts'
import {
  type AlbumInfo,
  type BlobKind,
  type Item,
  arrange,
  isId,
  isKind,
  isPossibleSize,
  isRecord,
  pairLive,
  readItem,
  readText,
} from './item.ts'
import { type Context, serve } from './rpc.ts'
import { largestPicture } from './sniff.ts'

export interface PasswordParams {
  salt: string
  memory_kib: number
  iterations: number
}

/** What guests may still upload with this link. */
export interface UploadLimits {
  items: number
  bytes: number
  largest: number
}

export interface Opened {
  /** Null if guests may not upload. */
  upload: UploadLimits | null
}

/** What a guest needs for one upload. */
export interface GuestPass {
  token: string
  /** Photos are encrypted for this person. Belongs to the album, that was checked. */
  owner: string
}

interface Entry {
  file: AlbumFile
  stored: Map<BlobKind, number>
  readers: Map<BlobKind, Promise<BlobReader>>
}

const ready = init()
// Whoever needs it gets the error. The page may also be left before it is loaded.
ready.catch(() => {})
const entries = new Map<string, Entry>()

let link: { id: string; keys: Link } | null = null
let television: { screen: Television; code: string } | null = null
let token = ''
let album: { id: string; keys: Album } | null = null
/** Only the server says so. */
let claimedOwner = ''
/** The album whose metadata were opened. They name the real owner. */
let described: Album | null = null
let renewal: Promise<void> | null = null

const text = (value: unknown): string => {
  if (typeof value !== 'string') throw new Failure('server')
  return value
}

async function record(answer: Promise<unknown>): Promise<Record<string, unknown>> {
  const value = await answer
  if (!isRecord(value)) throw new Failure('server')
  return value
}

async function openLink(): Promise<Opened> {
  if (!link) throw new Failure('unauthorized')
  const { id, keys } = link
  const answer = await record(
    json(`/v1/public/links/${id}/open`, { json: { access_key: keys.accessKey() } }),
  )
  const albumId = text(answer['album_id'])
  album = { id: albumId, keys: keys.openAlbum(albumId, text(answer['sealed_album_key'])) }
  token = text(answer['token'])
  claimedOwner = text(answer['owner_public_identity'])
  if (answer['allow_upload'] !== true) return { upload: null }
  const limits = await record(Promise.resolve(answer['upload']))
  const [items, bytesLeft, largest] = ['items_left', 'bytes_left', 'max_file_bytes'].map((name) => {
    const value = limits[name]
    if (typeof value !== 'number' || !(value >= 0)) throw new Failure('server')
    return value
  })
  return { upload: { items: items ?? 0, bytes: bytesLeft ?? 0, largest: largest ?? 0 } }
}

/** The token of a link ends after an hour and when its owner changes the link. */
async function authorized<T>(run: () => Promise<T>): Promise<T> {
  const used = token
  try {
    return await run()
  } catch (error) {
    if (toFailure(error).code !== 'unauthorized' || !link) throw error
    if (token === used) {
      renewal ??= (async () => {
        try {
          await openLink()
        } catch (problem) {
          const { code } = toFailure(problem)
          // The link itself is over, which is something else than one missing file.
          throw code === 'not_found' || code === 'forbidden' ? new Failure('unauthorized') : problem
        }
      })().finally(() => {
        renewal = null
      })
      await renewal
    }
    return run()
  }
}

const load = (path: string, signal?: AbortSignal, range?: readonly [number, number]) =>
  retry(
    () => authorized(() => bytes(path, { token, signal, ...(range ? { range } : {}) })),
    signal,
  )

const blobPath = (id: string, kind: BlobKind) => `/v1/public/files/${id}/blobs/${kind}`

function find(id: string, kind: BlobKind): { entry: Entry; stored: number } {
  const entry = entries.get(id)
  const stored = entry?.stored.get(kind)
  if (!entry || stored === undefined) throw new Failure('not_found')
  return { entry, stored }
}

function readerFor(id: string, kind: BlobKind): Promise<BlobReader> {
  const { entry, stored } = find(id, kind)
  let reader = entry.readers.get(kind)
  if (!reader) {
    reader = (async () => {
      const header = await load(blobPath(id, kind), undefined, [0, headerLength()])
      return entry.file.openBlob(kind, header, stored)
    })()
    entry.readers.set(kind, reader)
    reader.catch(() => entry.readers.delete(kind))
  }
  return reader
}

function addEntry(raw: unknown): Item | null {
  if (!isRecord(raw) || !album) return null
  const id = raw['file_id']
  if (!isId(id)) return null
  const stored = new Map<BlobKind, number>()
  for (const blob of Array.isArray(raw['blobs']) ? raw['blobs'] : []) {
    if (isRecord(blob) && isKind(blob['kind']) && Number.isSafeInteger(blob['size'])) {
      stored.set(blob['kind'], blob['size'] as number)
    }
  }
  const original = stored.get('original')
  if (original === undefined) return null
  const file = album.keys.openFile(
    id,
    text(raw['sealed_file_key']),
    text(raw['sealed_metadata']),
  )
  const item = readItem(id, JSON.parse(file.metadata), [...stored.keys()])
  if (!item || !isPossibleSize(item.size, original)) {
    file.free()
    return null
  }
  // Readers that are still in use keep their keys, they are independent of the file.
  entries.get(id)?.file.free()
  entries.set(id, { file, stored, readers: entries.get(id)?.readers ?? new Map() })
  return item
}

const api = {
  /** The password settings of a link, or null if it has none. */
  async info(id: string, { signal }: Context): Promise<PasswordParams | null> {
    const answer = await record(retry(() => json(`/v1/public/links/${id}`, { signal }), signal))
    const password = answer['password']
    if (password === undefined || password === null) return null
    if (!isRecord(password)) throw new Failure('server')
    return {
      salt: text(password['salt']),
      memory_kib: Number(password['memory_kib']),
      iterations: Number(password['iterations']),
    }
  },

  async open(
    id: string,
    secret: string,
    password: string | null,
    params: PasswordParams | null,
  ): Promise<Opened> {
    await ready
    link?.keys.free()
    link = null
    described = null
    const keys =
      params && password !== null
        ? Link.openWithPassword(
            id,
            secret,
            password,
            params.salt,
            params.memory_kib,
            params.iterations,
          )
        : Link.open(id, secret)
    link = { id, keys }
    return openLink()
  },

  async album({ signal, progress }: Context): Promise<AlbumInfo> {
    const items: Item[] = []
    let unreadable = 0
    let description: Record<string, unknown> = {}
    let next: string | null = null
    do {
      const query: string = next === null ? '' : `?after=${encodeURIComponent(next)}`
      const page: Record<string, unknown> = await record(
        retry(() => authorized(() => json(`/v1/public/album${query}`, { token, signal })), signal),
      )
      if (!album) throw new Failure('unauthorized')
      const metadata: unknown = JSON.parse(album.keys.openMetadata(text(page['sealed_metadata'])))
      described = album.keys
      // A television gets its album from the app itself, and its answers name no owner.
      if (link) described.checkOwner(claimedOwner)
      if (isRecord(metadata)) description = metadata
      for (const raw of Array.isArray(page['entries']) ? page['entries'] : []) {
        let item: Item | null = null
        try {
          item = addEntry(raw)
        } catch {
          // One damaged entry must not hide the rest.
        }
        if (item) items.push(item)
        else unreadable++
      }
      const after = page['next']
      next = typeof after === 'string' && after !== next ? after : null
      progress(items.length)
    } while (next !== null)
    const oldestFirst = description['sort'] === 'oldest_first'
    const liveVideos = pairLive(items)
    return {
      name: readText(description, 'name', 200),
      description: readText(description, 'description', 4000),
      oldestFirst,
      items: arrange(items, liveVideos, oldestFirst),
      liveVideos,
      unreadable,
    }
  },

  /** A thumbnail or preview as a whole, or null if it is far too large to be one. */
  async picture(
    id: string,
    kind: 'thumbnail' | 'preview',
    { signal }: Context,
  ): Promise<Uint8Array | null> {
    const { entry, stored } = find(id, kind)
    if (stored > largestPicture(kind).bytes) return null
    return entry.file.decrypt(kind, await load(blobPath(id, kind), signal))
  },

  /** Size of the decrypted content. */
  async size(id: string, kind: BlobKind): Promise<number> {
    return (await readerFor(id, kind)).size
  },

  /** The bytes from `start` to `end`. Only the chunks around them are loaded. */
  async read(
    id: string,
    kind: BlobKind,
    start: number,
    end: number,
    { signal }: Context,
  ): Promise<Uint8Array> {
    const reader = await readerFor(id, kind)
    const output = new Uint8Array(end - start)
    if (output.length === 0) return output
    const [first = 0, last = 0] = reader.chunksFor(start, end)
    const [from = 0] = reader.storedRange(first)
    const [, to = 0] = reader.storedRange(last - 1)
    const stored = await load(blobPath(id, kind), signal, [from, to])
    for (let index = first; index < last; index++) {
      const [storedStart = 0, storedEnd = 0] = reader.storedRange(index)
      const plain = reader.decryptChunk(index, stored.subarray(storedStart - from, storedEnd - from))
      const [plainStart = 0, plainEnd = 0] = reader.plainRange(index)
      const cut = plain.subarray(
        Math.max(0, start - plainStart),
        Math.min(plainEnd, end) - plainStart,
      )
      output.set(cut, Math.max(0, plainStart - start))
    }
    return output
  },

  /** For uploads by guests, which run in their own worker. Ask before every file: only then
   * it is certain that the owner of the album gets it, and nobody the server made up. */
  async guestPass(refused: string | null): Promise<GuestPass> {
    if (refused !== null && refused === token) {
      await authorized(async () => {
        if (token === refused) throw new Failure('unauthorized')
      })
    }
    if (!described) throw new Failure('owner_mismatch')
    described.checkOwner(claimedOwner)
    return { token, owner: claimedOwner }
  },

  async startTelevision(): Promise<{ code: string; safetyCode: string }> {
    await ready
    television?.screen.free()
    television = null
    album = null
    described = null
    token = ''
    for (const entry of entries.values()) entry.file.free()
    entries.clear()
    const screen = new Television()
    const answer = await record(
      retry(() => json('/v1/tv', { json: { public_key: screen.publicKey } })),
    )
    television = { screen, code: text(answer['code']) }
    token = text(answer['tv_token'])
    return { code: television.code, safetyCode: screen.safetyCode }
  },

  /** The ID of the album that was sent, or null while nothing was sent. */
  async televisionAlbum(): Promise<string | null> {
    if (!television) throw new Failure('unauthorized')
    const answer = await record(json('/v1/tv/session', { token }))
    if (answer['album_id'] === undefined) return null
    const id = text(answer['album_id'])
    if (album?.id !== id) {
      album = { id, keys: television.screen.openAlbum(id, text(answer['sealed_album_key'])) }
    }
    return id
  },

  async endTelevision(): Promise<void> {
    if (!television) return
    const { code, screen } = television
    television = null
    screen.free()
    await call(`/v1/tv/${code}`, { method: 'DELETE', token, keepalive: true })
  },
}

export type Vault = typeof api

serve(api)
