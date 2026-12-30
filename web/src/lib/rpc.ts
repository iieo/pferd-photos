import { Failure, type FailureCode, toFailure } from './failure.ts'

/** What a worker offers. The last argument is always the context below. */
export interface Context {
  signal: AbortSignal
  progress: (value: number) => void
}

type Method = (...args: never[]) => Promise<unknown>
type Request = { id: number; name: string; args: unknown[] } | { cancel: number }
type Reply =
  | { id: number; value: unknown }
  | { id: number; code: FailureCode; retryAfter: number }
  | { id: number; progress: number }

type WithoutContext<Args extends unknown[]> = Args extends [...infer Rest, Context] ? Rest : Args

export interface CallSettings {
  signal?: AbortSignal | undefined
  progress?: ((value: number) => void) | undefined
}

export type Client<Api> = {
  [Name in keyof Api]: Api[Name] extends (...args: infer Args) => infer Result
    ? (args: WithoutContext<Args>, settings?: CallSettings) => Result
    : never
}

function transferable(value: unknown): Transferable[] {
  if (value instanceof Uint8Array) return [value.buffer as ArrayBuffer]
  return []
}

export function serve(api: object): void {
  const running = new Map<number, AbortController>()
  const post = (reply: Reply, transfer: Transferable[] = []) => {
    self.postMessage(reply, { transfer })
  }
  self.addEventListener('message', (event: MessageEvent<Request>) => {
    const request = event.data
    if ('cancel' in request) {
      running.get(request.cancel)?.abort()
      return
    }
    const { id, name, args } = request
    const controller = new AbortController()
    running.set(id, controller)
    const context: Context = {
      signal: controller.signal,
      progress: (progress) => post({ id, progress }),
    }
    const method = (api as Record<string, Method>)[name]
    void (async () => {
      try {
        if (!method) throw new Failure('server')
        const value = await method(...(args as never[]), context as never)
        post({ id, value }, transferable(value))
      } catch (error) {
        const { code, retryAfter } = toFailure(error)
        post({ id, code, retryAfter })
      } finally {
        running.delete(id)
      }
    })()
  })
}

export function connect<Api>(worker: Worker): Client<Api> {
  interface Waiting extends CallSettings {
    resolve: (value: unknown) => void
    reject: (error: Failure) => void
    stop: () => void
  }
  const waiting = new Map<number, Waiting>()
  let next = 0
  worker.addEventListener('message', (event: MessageEvent<Reply>) => {
    const reply = event.data
    const entry = waiting.get(reply.id)
    if (!entry) return
    if ('progress' in reply) {
      entry.progress?.(reply.progress)
      return
    }
    waiting.delete(reply.id)
    entry.signal?.removeEventListener('abort', entry.stop)
    if ('code' in reply) entry.reject(new Failure(reply.code, reply.retryAfter))
    else entry.resolve(reply.value)
  })
  worker.addEventListener('error', () => {
    for (const entry of waiting.values()) entry.reject(new Failure('server'))
    waiting.clear()
  })
  const send = (name: string, args: unknown[], settings: CallSettings) =>
    new Promise((resolve, reject) => {
      if (settings.signal?.aborted) {
        reject(new Failure('aborted'))
        return
      }
      const id = next++
      const stop = () => {
        waiting.delete(id)
        worker.postMessage({ cancel: id } satisfies Request)
        reject(new Failure('aborted'))
      }
      settings.signal?.addEventListener('abort', stop, { once: true })
      waiting.set(id, { ...settings, resolve, reject, stop })
      worker.postMessage({ id, name, args } satisfies Request)
    })
  return new Proxy({} as Client<Api>, {
    get: (_, name) => (args: unknown[], settings: CallSettings = {}) =>
      send(String(name), args, settings),
  })
}
