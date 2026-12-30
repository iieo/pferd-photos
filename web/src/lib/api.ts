import { Failure, type FailureCode, toFailure } from './failure.ts'

export interface CallOptions {
  method?: string
  token?: string
  json?: unknown
  range?: readonly [start: number, end: number]
  signal?: AbortSignal | undefined
  keepalive?: boolean
}

const CODES: Record<number, FailureCode> = {
  400: 'invalid',
  401: 'unauthorized',
  403: 'forbidden',
  404: 'not_found',
  409: 'invalid',
  413: 'quota',
  429: 'rate_limited',
}

export const failureFor = (status: number, retryAfter: string | null) =>
  new Failure(CODES[status] ?? 'server', Number(retryAfter) || 0)

export async function call(path: string, options: CallOptions = {}): Promise<Response> {
  const headers: Record<string, string> = {}
  if (options.token) headers['authorization'] = `Bearer ${options.token}`
  if (options.json !== undefined) headers['content-type'] = 'application/json'
  if (options.range) headers['range'] = `bytes=${options.range[0]}-${options.range[1] - 1}`
  let response: Response
  try {
    response = await fetch(path, {
      method: options.method ?? (options.json === undefined ? 'GET' : 'POST'),
      headers,
      body: options.json === undefined ? null : JSON.stringify(options.json),
      signal: options.signal ?? null,
      keepalive: options.keepalive ?? false,
      credentials: 'omit',
      referrerPolicy: 'no-referrer',
      // For parts Chrome sometimes answers from its memory with the first few bytes only.
      cache: options.range ? 'no-store' : 'default',
      redirect: 'error',
    })
  } catch (error) {
    if (options.signal?.aborted) throw new Failure('aborted')
    if (error instanceof TypeError) throw new Failure('offline')
    throw error
  }
  if (!response.ok) throw failureFor(response.status, response.headers.get('retry-after'))
  return response
}

async function body<T>(read: Promise<T>, signal?: AbortSignal): Promise<T> {
  try {
    return await read
  } catch (error) {
    if (signal?.aborted) throw new Failure('aborted')
    // A body that breaks off is a lost connection, not a wrong answer.
    if (error instanceof SyntaxError) throw new Failure('server')
    throw new Failure('offline')
  }
}

export const json = async (path: string, options: CallOptions = {}): Promise<unknown> =>
  body((await call(path, options)).json(), options.signal)

export async function bytes(path: string, options: CallOptions = {}): Promise<Uint8Array> {
  const response = await call(path, options)
  const content = new Uint8Array(await body(response.arrayBuffer(), options.signal))
  if (options.range && content.length !== options.range[1] - options.range[0]) {
    throw new Failure('damaged')
  }
  return content
}

export function sleep(ms: number, signal?: AbortSignal): Promise<void> {
  return new Promise((resolve, reject) => {
    if (signal?.aborted) {
      reject(new Failure('aborted'))
      return
    }
    const stop = () => {
      clearTimeout(timer)
      reject(new Failure('aborted'))
    }
    const timer = setTimeout(() => {
      signal?.removeEventListener('abort', stop)
      resolve()
    }, ms)
    signal?.addEventListener('abort', stop, { once: true })
  })
}

const DELAYS = [500, 1500, 4000]

/** For requests that change nothing or may be repeated. */
export async function retry<T>(run: () => Promise<T>, signal?: AbortSignal): Promise<T> {
  for (const delay of DELAYS) {
    try {
      return await run()
    } catch (error) {
      const { code, retryAfter } = toFailure(error)
      const isTemporary = code === 'offline' || code === 'server' || code === 'rate_limited'
      if (!isTemporary || retryAfter > 30) throw error
      await sleep(Math.max(delay, retryAfter * 1000), signal)
    }
  }
  return run()
}
