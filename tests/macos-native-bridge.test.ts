import test from 'node:test'
import assert from 'node:assert/strict'

import {
  _resetNativeBridgeForTests,
  callNative,
  claimNativeBridge,
  hasNativeBridge,
} from '../packages/core/src/platform/native.darwin.ts'
import { DarwinFS } from '../packages/core/src/platform/fs.darwin.ts'

function withFakeWindow(setup: (win: Record<string, any>) => void, fn: () => Promise<void> | void) {
  const prev = (globalThis as any).window
  const fakeWindow: Record<string, any> = {}
  setup(fakeWindow)
  ;(globalThis as any).window = fakeWindow
  _resetNativeBridgeForTests()
  return Promise.resolve(fn()).finally(() => {
    _resetNativeBridgeForTests()
    if (prev === undefined) delete (globalThis as any).window
    else (globalThis as any).window = prev
  })
}

test('claimNativeBridge claims the one-shot nonce once and caches it', async () => {
  let calls = 0
  await withFakeWindow(
    (win) => {
      win.__tplClaimNative = () => {
        calls += 1
        delete win.__tplClaimNative
        return { nonce: 'abc123', version: '1.0.0', pid: 42 }
      }
      win.webkit = {
        messageHandlers: {
          _tpl: {
            postMessage: async (msg: any) => ({ ok: true, result: msg }),
          },
        },
      }
    },
    async () => {
      assert.equal(hasNativeBridge(), true)
      assert.equal(calls, 1)
      assert.equal((globalThis as any).window.__tplClaimNative, undefined)

      // Repeated claim returns cached info without re-calling hook
      const second = claimNativeBridge()
      assert.deepEqual(second, { nonce: 'abc123', version: '1.0.0', pid: 42 })
      assert.equal(calls, 1)

      const echoed = await callNative<any>('fs.exists', { path: '/tmp/x' })
      assert.deepEqual(echoed, { nonce: 'abc123', op: 'fs.exists', params: { path: '/tmp/x' } })
    },
  )
})

test('hasNativeBridge returns false when libtpl.dylib is not loaded', async () => {
  await withFakeWindow(
    () => {},
    async () => {
      assert.equal(hasNativeBridge(), false)
      await assert.rejects(() => callNative('fs.exists', { path: '/tmp/x' }), /unavailable/)
    },
  )
})

test('callNative propagates native error replies', async () => {
  await withFakeWindow(
    (win) => {
      win.__tplClaimNative = () => ({ nonce: 'sec', version: '1.0.0', pid: 7 })
      win.webkit = {
        messageHandlers: {
          _tpl: {
            postMessage: async () => ({ ok: false, error: 'ENOENT: missing file' }),
          },
        },
      }
    },
    async () => {
      await assert.rejects(() => callNative('fs.readText', { path: '/nope' }), /ENOENT: missing file/)
    },
  )
})

test('callNative rejects when the native handler never replies before timeoutMs', async () => {
  await withFakeWindow(
    (win) => {
      win.__tplClaimNative = () => ({ nonce: 'tmo', version: '1.0.0', pid: 9 })
      win.webkit = {
        messageHandlers: {
          _tpl: {
            postMessage: () => new Promise(() => {}),
          },
        },
      }
    },
    async () => {
      await assert.rejects(() => callNative('shell.run', { cmd: 'sleep 99' }, 30), /timeout after 30ms/)
    },
  )
})

test('DarwinFS routes fs operations through _tpl when native bridge is active', async () => {
  const seen: Array<{ op: string; params: Record<string, unknown> }> = []
  await withFakeWindow(
    (win) => {
      win.__tplClaimNative = () => ({ nonce: 'n1', version: '1.0.0', pid: 10 })
      win.webkit = {
        messageHandlers: {
          _tpl: {
            postMessage: async (msg: any) => {
              seen.push({ op: msg.op, params: msg.params })
              switch (msg.op) {
                case 'fs.exists': return { ok: true, result: true }
                case 'fs.isDirectory': return { ok: true, result: 1 }
                case 'fs.stat': return { ok: true, result: { isDirectory: false, isFile: true, mtimeMs: 1234 } }
                case 'fs.list': return { ok: true, result: ['a.md'] }
                case 'fs.listEntries': return { ok: true, result: [{ name: 'a.md', isDirectory: false }] }
                case 'fs.readText': return { ok: true, result: 'hello' }
                case 'fs.walkDir': return { ok: true, result: ['/x/a.md'] }
                default: return { ok: true, result: true }
              }
            },
          },
        },
      }
    },
    async () => {
      const fs = new DarwinFS()
      assert.equal(await fs.exists('/x/a.md'), true)
      assert.equal(await fs.isDirectory('/x'), true)
      const st = await fs.stat('/x/a.md')
      assert.equal(st.isFile(), true)
      assert.equal(st.isDirectory(), false)
      assert.equal(st.mtimeMs, 1234)
      await fs.mkdir('/x/sub')
      assert.deepEqual(await fs.list('/x'), ['a.md'])
      assert.deepEqual(await fs.listEntries('/x'), [{ name: 'a.md', isDirectory: false }])
      assert.equal(await fs.readText('/x/a.md'), 'hello')
      await fs.writeText('/x/a.md', 'hi')
      await fs.appendText('/x/a.md', '!')
      await fs.copy('/x/a.md', '/x/b.md')
      assert.deepEqual(await fs.walkDir('/x', { exts: ['.md'] }), ['/x/a.md'])
      await fs.remove('/x/b.md')

      assert.deepEqual(
        seen.map(item => item.op),
        [
          'fs.exists',
          'fs.isDirectory',
          'fs.stat',
          'fs.mkdir',
          'fs.list',
          'fs.listEntries',
          'fs.readText',
          'fs.writeText',
          'fs.appendText',
          'fs.copy',
          'fs.walkDir',
          'fs.remove',
        ],
      )
    },
  )
})
