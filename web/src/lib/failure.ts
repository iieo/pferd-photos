export type FailureCode =
  | 'offline'
  | 'forbidden'
  | 'not_found'
  | 'unauthorized'
  | 'rate_limited'
  | 'quota'
  | 'invalid'
  | 'damaged'
  | 'newer_version'
  | 'owner_mismatch'
  | 'aborted'
  | 'server'

/** The message is the code, so nothing private can get into it. */
export class Failure extends Error {
  readonly code: FailureCode
  readonly retryAfter: number

  constructor(code: FailureCode, retryAfter = 0) {
    super(code)
    this.name = 'Failure'
    this.code = code
    this.retryAfter = retryAfter
  }
}

export function toFailure(error: unknown): Failure {
  if (error instanceof Failure) return error
  if (error instanceof DOMException && error.name === 'AbortError') return new Failure('aborted')
  if (error instanceof Error) {
    // These are the messages of the WebAssembly module.
    if (error.message === 'decrypt' || error.message === 'invalid') return new Failure('damaged')
    if (error.message === 'newer_version' || error.message === 'owner_mismatch') {
      return new Failure(error.message)
    }
  }
  return new Failure('server')
}

export const isAborted = (error: unknown) => toFailure(error).code === 'aborted'
