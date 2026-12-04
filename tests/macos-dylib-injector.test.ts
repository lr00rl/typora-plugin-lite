import test from 'node:test'
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

import {
  injectDylibBuffer,
  inspectMachO,
  removeDylibBuffer,
// @ts-expect-error ESM installer helper without .d.ts
} from '../packages/installer/lib/inject-dylib.mjs'

interface SliceReport {
  arch: string
  ncmds: number
  sizeofcmds: number
  freePadding: number
  present: boolean
  weak: boolean
}

const IS_DARWIN = process.platform === 'darwin'

test('inject-dylib injects, stays idempotent, and cleanly removes LC_LOAD_WEAK_DYLIB on universal Mach-O', { skip: !IS_DARWIN }, () => {
  const dir = mkdtempSync(join(tmpdir(), 'tpl-inject-test-'))
  try {
    const srcPath = join(dir, 'host.c')
    const binPath = join(dir, 'host')
    writeFileSync(srcPath, '#include <stdio.h>\nint main(void) { puts("OK"); return 0; }\n')
    execFileSync('clang', [
      '-arch', 'arm64',
      '-arch', 'x86_64',
      '-mmacosx-version-min=12.0',
      '-Wl,-rpath,@executable_path',
      '-Wl,-headerpad,0x100',
      '-o', binPath,
      srcPath,
    ])

    const original = readFileSync(binPath)
    const dylibName = '@rpath/libtpl.dylib'

    const before = inspectMachO(original, dylibName) as SliceReport[]
    assert.equal(before.length, 2)
    assert.ok(before.every(s => !s.present && s.freePadding >= 48))

    const first = injectDylibBuffer(original, dylibName) as { buffer: Buffer; modified: boolean; slices: SliceReport[] }
    assert.equal(first.modified, true)
    assert.ok(first.slices.every(s => s.present && s.weak))

    // Idempotent second injection makes no changes
    const second = injectDylibBuffer(first.buffer, dylibName) as { buffer: Buffer; modified: boolean; slices: SliceReport[] }
    assert.equal(second.modified, false)
    assert.ok(second.buffer.equals(first.buffer))

    // Write injected binary, sign ad-hoc, check otool sees LC_LOAD_WEAK_DYLIB, and run it
    // (missing dylib must NOT crash because load command is weak!)
    writeFileSync(binPath, first.buffer)
    execFileSync('codesign', ['-f', '-s', '-', binPath], { stdio: 'ignore' })
    const otoolOut = execFileSync('otool', ['-arch', 'arm64', '-l', binPath], { encoding: 'utf8' })
    assert.match(otoolOut, /LC_LOAD_WEAK_DYLIB/)
    assert.match(otoolOut, /@rpath\/libtpl\.dylib/)

    const runOut = execFileSync(binPath, { encoding: 'utf8' }).trim()
    assert.equal(runOut, 'OK')

    // Removing restores byte-for-byte equality with the original binary
    const removed = removeDylibBuffer(first.buffer, dylibName) as { buffer: Buffer; modified: boolean; slices: SliceReport[] }
    assert.equal(removed.modified, true)
    assert.ok(removed.slices.every(s => !s.present))
    assert.ok(removed.buffer.equals(original), 'removed buffer should match original byte-for-byte')
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
})
