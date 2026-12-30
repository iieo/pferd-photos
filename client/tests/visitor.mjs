// A browser without a page, for the test in server.rs.
import assert from 'node:assert/strict'
import { readFile, writeFile } from 'node:fs/promises'
import { pathToFileURL } from 'node:url'

const folder = process.env.PHOTOS_TEST_WASM
const photo = await import(pathToFileURL(`${folder}/photo.js`))
photo.initSync({ module: await readFile(`${folder}/photo_bg.wasm`) })

const [server, mode, address, password, target] = process.argv.slice(2)

async function call(path, { token, ...options } = {}) {
  const headers = { ...options.headers }
  if (token) headers.authorization = `Bearer ${token}`
  if (typeof options.body === 'string') headers['content-type'] = 'application/json'
  const response = await fetch(server + path, { ...options, headers })
  assert.ok(response.ok, `${path} ${response.status}`)
  return response
}
const post = (path, body, token) =>
  call(path, { method: 'POST', body: JSON.stringify(body), token })
const bytes = async (path, token, start, end) => {
  const headers = { range: `bytes=${start}-${end - 1}` }
  return new Uint8Array(await (await call(path, { token, headers })).arrayBuffer())
}

async function showAlbum(album, token) {
  const page = await (await call('/v1/public/album', { token })).json()
  const { name } = JSON.parse(album.openMetadata(page.sealed_metadata))
  const files = page.entries.map((entry) => ({
    ...entry,
    file: album.openFile(entry.file_id, entry.sealed_file_key, entry.sealed_metadata),
  }))
  for (const { file } of files) {
    const metadata = JSON.parse(file.metadata)
    assert.ok(metadata.name && !('private' in metadata) && !('location' in metadata))
  }
  return { name, files }
}

if (mode === 'tv') {
  const { publicKey, seed, safetyCode } = new photo.Television()
  const { code, tv_token: token } = await (await post('/v1/tv', { public_key: publicKey })).json()
  console.log(`${server}/tv#${code}.${safetyCode.replaceAll(' ', '')}`)
  const screen = photo.Television.fromSeed(seed)
  for (;;) {
    const session = await (await call('/v1/tv/session', { token })).json()
    if (session.album_id) {
      const album = screen.openAlbum(session.album_id, session.sealed_album_key)
      const { name, files } = await showAlbum(album, token)
      console.log(name, files.length)
      break
    }
    await new Promise((resolve) => setTimeout(resolve, 200))
  }
} else {
  const { pathname, hash } = new URL(address)
  const id = pathname.split('/').pop()
  const secret = hash.slice(1)
  const info = await (await call(`/v1/public/links/${id}`)).json()
  assert.equal(Boolean(info.password), password !== '')
  const { salt, memory_kib, iterations } = info.password ?? {}
  const open = (text) =>
    info.password
      ? photo.Link.openWithPassword(id, secret, text, salt, memory_kib, iterations)
      : photo.Link.open(id, secret)
  if (info.password) {
    const body = JSON.stringify({ access_key: open('falsch').accessKey() })
    const headers = { 'content-type': 'application/json' }
    const url = `${server}/v1/public/links/${id}/open`
    const refused = await fetch(url, { method: 'POST', headers, body })
    assert.equal(refused.status, 403)
  }
  const link = open(password)
  const answer = await (
    await post(`/v1/public/links/${id}/open`, { access_key: link.accessKey() })
  ).json()
  const { token } = answer
  const album = link.openAlbum(answer.album_id, answer.sealed_album_key)
  assert.throws(() => photo.Link.open('0'.repeat(32), secret).openAlbum(id, answer.sealed_album_key), /decrypt/)

  assert.throws(() => album.checkOwner(answer.owner_public_identity), /^Error: owner_mismatch$/)
  const { files } = await showAlbum(album, token)
  album.checkOwner(answer.owner_public_identity)
  assert.throws(() => album.checkOwner(new photo.Television().publicKey), /owner_mismatch/)
  const { file, file_id, blobs } = files[0]
  const path = `/v1/public/files/${file_id}/blobs`
  const stored = (kind) => blobs.find((blob) => blob.kind === kind).size
  const small = file.decrypt('thumbnail', await bytes(`${path}/thumbnail`, token, 0, stored('thumbnail')))
  assert.equal(small[0], 0xff)
  const header = await bytes(`${path}/original`, token, 0, photo.headerLength())
  const reader = file.openBlob('original', header, stored('original'))
  const output = new Uint8Array(reader.size)
  const [first, last] = reader.chunksFor(0, reader.size)
  for (let index = first; index < last; index++) {
    const [start, end] = reader.storedRange(index)
    const plain = reader.decryptChunk(index, await bytes(`${path}/original`, token, start, end))
    output.set(plain, reader.plainRange(index)[0])
  }
  await writeFile(target, output)

  await sendAsGuest(id, answer)
}

function guestPicture(bytes) {
  return new photo.GuestFile('0'.repeat(32), new photo.Television().publicKey).encryptPicture('thumbnail', bytes)
}

async function sendAsGuest(linkId, { token, owner_public_identity }) {
  const head = await readFile(new URL('./gps.jpg.hex', import.meta.url), 'utf8')
  const jpeg = new Uint8Array(Buffer.from(head.trim(), 'hex'))
  const original = new Uint8Array(700_000).fill(7)
  original.set(jpeg.subarray(0, -2))
  original.set(jpeg.subarray(-2), original.length - 2)
  const unknown = new photo.GuestFile(linkId, owner_public_identity)
  const refused = unknown.startOriginal(jpeg.length, (offset, length) =>
    jpeg.map((byte) => byte ^ 1).slice(offset, offset + length))
  assert.equal(unknown.hasLocationTrack, true)
  assert.throws(() => refused.encrypt(jpeg), /invalid/)
  assert.throws(() => guestPicture(jpeg.slice(0, 40)), /invalid/)
  const guest = new photo.GuestFile(linkId, owner_public_identity)
  const send = async (stored) => {
    const { upload_id, part_size } = await (
      await post('/v1/public/uploads', { size: stored.length }, token)
    ).json()
    for (let n = 0; n * part_size < stored.length; n++) {
      const body = stored.slice(n * part_size, (n + 1) * part_size)
      const headers = { 'x-content-sha256': photo.sha256Hex(body) }
      await call(`/v1/public/uploads/${upload_id}/parts/${n}`, { method: 'PUT', token, headers, body })
    }
    await call(`/v1/public/uploads/${upload_id}/complete`, { method: 'POST', token })
    return upload_id
  }
  const read = (offset, length) => original.slice(offset, offset + length)
  const writer = guest.startOriginal(original.length, read)
  const pieces = [writer.header]
  for (;;) {
    const [start, end] = writer.nextRange()
    if (start === end) break
    pieces.push(writer.encrypt(original.slice(start, end)))
  }
  const stored = new Uint8Array(Buffer.concat(pieces))
  assert.equal(stored.length, writer.storedSize)
  assert.equal(guest.hasLocationTrack, false)
  const blobs = [
    { kind: 'original', upload_id: await send(stored) },
    { kind: 'thumbnail', upload_id: await send(guest.encryptPicture('thumbnail', jpeg)) },
  ]
  const metadata = {
    name: 'gast.jpg', mime: 'image/jpeg', media: 'photo', taken_at: Date.now(),
    width: 4, height: 3, private: 'weg',
  }
  const sealed_metadata = guest.sealMetadata(JSON.stringify(metadata))
  await post('/v1/public/inbox', { id: guest.id, guest_key: guest.guestKey, sealed_metadata, blobs }, token)
}
