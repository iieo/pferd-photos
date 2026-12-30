/** The person who shares, played by the real client library (`tests/seed`). */
import { type ChildProcess, spawn } from 'node:child_process'
import { join } from 'node:path'
import { createInterface } from 'node:readline'

import { type Page, test as base } from '@playwright/test'

import { type Network, makeNetwork } from './network.ts'

export const fixture = (name: string) => join(import.meta.dirname, '../.fixtures', name)

export interface SeedFile {
  path: string
  name: string
  mime: string
  media: 'photo' | 'video'
  taken_at: number
  width: number
  height: number
  thumbnail: string
  preview?: string | undefined
  small?: string
  duration_ms?: number
  caption?: string
  camera?: string
  file_id?: string
  live_partner_id?: string
}

const DAY = 86_400_000
/** 14 June 2026, 11:42 in Berlin. */
export const JUNE = Date.UTC(2026, 5, 14, 9, 42)

export const photo = (n: number, change: Partial<SeedFile> = {}): SeedFile => ({
  path: fixture(`${n}.jpg`),
  name: `IMG_${String(n).padStart(4, '0')}.jpg`,
  mime: 'image/jpeg',
  media: 'photo',
  taken_at: JUNE - Math.floor(n / 6) * DAY - n * 60_000,
  width: n % 5 === 0 ? 1200 : 1600,
  height: n % 5 === 0 ? 1600 : 1200,
  thumbnail: fixture(`${n}.thumb.jpg`),
  preview: fixture(`${n}.jpg`),
  ...change,
})

export const video = (change: Partial<SeedFile> = {}): SeedFile => ({
  path: fixture('video.mp4'),
  name: 'VID_0001.mp4',
  mime: 'video/mp4',
  media: 'video',
  taken_at: JUNE,
  width: 1280,
  height: 720,
  duration_ms: 40_000,
  thumbnail: fixture('video.thumb.jpg'),
  ...change,
})

export class Owner {
  readonly #process: ChildProcess
  readonly #answers: ((line: string) => void)[] = []
  readonly ready: Promise<unknown>

  constructor() {
    const { PHOTOS_TEST_SEED: seed, PHOTOS_TEST_URL: url, PHOTOS_TEST_LOG: log } = process.env
    if (!seed || !url || !log) throw new Error('start tests/run-with-server.sh')
    this.#process = spawn(seed, [url, log], { stdio: ['pipe', 'pipe', 'inherit'] })
    this.ready = this.#next()
    if (!this.#process.stdout) throw new Error('no output')
    createInterface(this.#process.stdout).on('line', (line) => this.#answers.shift()?.(line))
  }

  #next(): Promise<Record<string, unknown>> {
    return new Promise((resolve, reject) => {
      this.#answers.push((line) => {
        const answer = JSON.parse(line) as Record<string, unknown>
        if (typeof answer['error'] === 'string') reject(new Error(answer['error']))
        else resolve(answer)
      })
    })
  }

  async #ask<T>(command: Record<string, unknown>): Promise<T> {
    await this.ready
    const answer = this.#next()
    this.#process.stdin?.write(`${JSON.stringify(command)}\n`)
    return (await answer) as T
  }

  async album(name: string, files: SeedFile[] = []): Promise<string> {
    const { id } = await this.#ask<{ id: string }>({ do: 'album', name })
    if (files.length > 0) await this.upload(id, files)
    return id
  }

  async upload(album: string, files: SeedFile[]): Promise<string[]> {
    return (await this.#ask<{ ids: string[] }>({ do: 'upload', album, files })).ids
  }

  async newId(): Promise<string> {
    return (await this.#ask<{ id: string }>({ do: 'id' })).id
  }

  link(album: string, options: Record<string, unknown> = {}): Promise<{ id: string; url: string }> {
    return this.#ask({ do: 'link', album, ...options })
  }

  deleteLink(id: string) {
    return this.#ask({ do: 'delete_link', id })
  }

  async inbox() {
    type Item = { id: string; name: string; taken_at: number; width: number; height: number }
    return (await this.#ask<{ items: Item[] }>({ do: 'inbox' })).items
  }

  accept(id: string, target: string): Promise<{ id: string; has_thumbnail: boolean }> {
    return this.#ask({ do: 'accept', id, target })
  }

  television(code: string, album: string): Promise<{ safety_code: string }> {
    return this.#ask({ do: 'television', code, album })
  }

  stopTelevision(code: string) {
    return this.#ask({ do: 'stop_television', code })
  }

  stop(): void {
    this.#process.stdin?.end()
  }
}

/** Fails the test if the page reports a problem, such as something the security policy
 * forbids. */
function watch(page: Page): string[] {
  const problems: string[] = []
  page.on('pageerror', (error) => problems.push(error.message))
  page.on('console', (message) => {
    // Refused requests are part of many tests and appear here as well. The second message is
    // what Firefox writes when its player stops reading a stream, for example to seek. The
    // third one belongs to the damaged photo that a guest tries to upload.
    const expected = /Failed to load resource|status of 4|ServiceWorker intercepted the request and|Image corrupt/
    if (message.type() === 'error' && !expected.test(message.text())) {
      problems.push(message.text())
    }
  })
  return problems
}

export const test = base.extend<{ problems: string[]; owner: Owner; network: Network }>({
  // One account per test, because an account keeps the same photo only once.
  // oxlint-disable-next-line no-empty-pattern
  owner: async ({}, use) => {
    const owner = new Owner()
    await owner.ready
    await use(owner)
    owner.stop()
  },
  // oxlint-disable-next-line no-empty-pattern
  network: async ({}, use) => {
    const network = await makeNetwork()
    await use(network)
    network.close()
  },
  problems: [
    async ({ page }, use) => {
      const problems = watch(page)
      await use(problems)
      base.expect(problems).toEqual([])
    },
    { auto: true },
  ],
})

export { expect } from '@playwright/test'
