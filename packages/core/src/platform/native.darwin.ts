/**
 * macOS native bridge client for `libtpl.dylib` (WKScriptMessageHandlerWithReply `_tpl`).
 *
 * `libtpl.dylib` injects a one-shot `window.__tplClaimNative()` hook at
 * document-start before any Markdown content loads. Calling `claimNativeBridge()`
 * once during core initialization captures the per-launch nonce in module closure
 * scope and deletes the global hook so untrusted document content cannot invoke
 * `_tpl`.
 */

export interface NativeBridgeClaim {
  nonce: string
  version: string
  pid: number
}

interface NativeReply<T = unknown> {
  ok: boolean
  result?: T
  error?: string
}

interface WKReplyHandler {
  postMessage(body: unknown): Promise<NativeReply>
}

let claimed = false
let nativeInfo: NativeBridgeClaim | null = null

function getMessageHandler(): WKReplyHandler | null {
  if (typeof window === 'undefined') return null
  const handlers = (window as any).webkit?.messageHandlers
  const handler = handlers?._tpl
  if (handler && typeof handler.postMessage === 'function') {
    return handler as WKReplyHandler
  }
  return null
}

/**
 * Claim the per-window nonce injected by `libtpl.dylib`. Idempotent within core;
 * subsequent calls return the cached info without touching `window`.
 */
export function claimNativeBridge(): NativeBridgeClaim | null {
  if (claimed) return nativeInfo
  claimed = true
  if (typeof window === 'undefined') return null
  const claimFn = (window as any).__tplClaimNative
  if (typeof claimFn !== 'function') {
    if (getMessageHandler()) {
      console.error(
        '[tpl:native] _tpl handler is present but window.__tplClaimNative is missing; ' +
        'another script may have claimed it before core.js loaded',
      )
    }
    return null
  }
  try {
    const info = claimFn()
    if (info && typeof info.nonce === 'string' && info.nonce.length > 0) {
      nativeInfo = {
        nonce: info.nonce,
        version: typeof info.version === 'string' ? info.version : 'unknown',
        pid: typeof info.pid === 'number' ? info.pid : 0,
      }
      return nativeInfo
    }
  } catch (err) {
    console.warn('[tpl:native] failed to claim native bridge nonce:', err)
  }
  return null
}

/** True when `libtpl.dylib` is loaded and the `_tpl` WKWebView handler is usable. */
export function hasNativeBridge(): boolean {
  const info = claimNativeBridge()
  return Boolean(info && getMessageHandler())
}

export function getNativeBridgeInfo(): Readonly<NativeBridgeClaim> | null {
  return claimNativeBridge()
}

const DEFAULT_NATIVE_TIMEOUT_MS = 60_000

export async function callNative<T = unknown>(
  op: string,
  params: Record<string, unknown> = {},
  timeoutMs = DEFAULT_NATIVE_TIMEOUT_MS,
): Promise<T> {
  const info = claimNativeBridge()
  const handler = getMessageHandler()
  if (!info || !handler) {
    throw new Error(`tpl native bridge unavailable for op "${op}"`)
  }
  const sendPromise = handler.postMessage({
    nonce: info.nonce,
    op,
    params,
  })
  let timer: ReturnType<typeof setTimeout> | null = null
  const reply = timeoutMs > 0
    ? await Promise.race([
        sendPromise,
        new Promise<never>((_, reject) => {
          timer = setTimeout(() => reject(new Error(`tpl native bridge timeout after ${timeoutMs}ms for op "${op}"`)), timeoutMs)
        }),
      ]).finally(() => {
        if (timer !== null) clearTimeout(timer)
      })
    : await sendPromise

  if (!reply || typeof reply !== 'object') {
    throw new Error(`tpl native bridge returned empty reply for "${op}"`)
  }
  if (!reply.ok) {
    throw new Error(reply.error || `tpl native bridge op "${op}" failed`)
  }
  return reply.result as T
}

/** Test-only reset helper so unit tests can exercise claimed/unclaimed states. */
export function _resetNativeBridgeForTests(): void {
  claimed = false
  nativeInfo = null
}
