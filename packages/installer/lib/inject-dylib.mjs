#!/usr/bin/env node
/**
 * Minimal, dependency-free Mach-O LC_LOAD_WEAK_DYLIB / LC_LOAD_DYLIB injector.
 *
 * Supports universal (fat) Mach-O binaries (x86_64 + arm64) and thin 64-bit
 * Mach-O binaries. Appends a single load command into the existing header
 * padding before the first section so no segment or section file offsets move.
 *
 * Usage:
 *   node inject-dylib.mjs check  <binary> <dylib-path>
 *   node inject-dylib.mjs inject <binary> <dylib-path> [--strong]
 *   node inject-dylib.mjs remove <binary> <dylib-path>
 */

import { readFileSync, writeFileSync, statSync, lstatSync, renameSync, chmodSync, unlinkSync } from 'node:fs'
import { randomBytes } from 'node:crypto'
import { fileURLToPath } from 'node:url'
import { resolve } from 'node:path'

const FAT_MAGIC = 0xcafebabe
const FAT_MAGIC_64 = 0xcafebabf
const MH_MAGIC_64 = 0xfeedfacf
const LC_SEGMENT_64 = 0x19
export const LC_LOAD_DYLIB = 0x0000000c
export const LC_LOAD_WEAK_DYLIB = 0x80000018

const DYLIB_CMDS = new Set([LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB])

function archName(cputype) {
  if (cputype === 0x0100000c) return 'arm64'
  if (cputype === 0x01000007) return 'x86_64'
  return `0x${cputype.toString(16)}`
}

function getSlices(buf) {
  if (buf.length < 32) {
    throw new Error(`File too small to be a Mach-O binary (${buf.length} bytes)`)
  }
  const beMagic = buf.readUInt32BE(0)
  if (beMagic === FAT_MAGIC) {
    const count = buf.readUInt32BE(4)
    const slices = []
    for (let i = 0; i < count; i++) {
      const base = 8 + i * 20
      const cputype = buf.readUInt32BE(base)
      const offset = buf.readUInt32BE(base + 8)
      const size = buf.readUInt32BE(base + 12)
      slices.push({ arch: archName(cputype), offset, size })
    }
    return slices
  }
  if (beMagic === FAT_MAGIC_64) {
    const count = buf.readUInt32BE(4)
    const slices = []
    for (let i = 0; i < count; i++) {
      const base = 8 + i * 32
      const cputype = buf.readUInt32BE(base)
      const offset = Number(buf.readBigUInt64BE(base + 8))
      const size = Number(buf.readBigUInt64BE(base + 16))
      slices.push({ arch: archName(cputype), offset, size })
    }
    return slices
  }
  const leMagic = buf.readUInt32LE(0)
  if (leMagic === MH_MAGIC_64) {
    const cputype = buf.readUInt32LE(4)
    return [{ arch: archName(cputype), offset: 0, size: buf.length }]
  }
  throw new Error(`Unsupported Mach-O magic: 0x${beMagic.toString(16)}`)
}

function parseSlice(buf, slice) {
  const { offset, size, arch } = slice
  const magic = buf.readUInt32LE(offset)
  if (magic !== MH_MAGIC_64) {
    throw new Error(`Slice ${arch} is not 64-bit little-endian Mach-O (magic=0x${magic.toString(16)})`)
  }
  const ncmds = buf.readUInt32LE(offset + 16)
  const sizeofcmds = buf.readUInt32LE(offset + 20)
  const commandsStart = offset + 32
  const commandsEnd = commandsStart + sizeofcmds
  if (commandsEnd > offset + size) {
    throw new Error(`Slice ${arch} load commands exceed slice bounds`)
  }

  let minSectionOffset = size
  const dylibMatches = []
  let pos = commandsStart

  for (let i = 0; i < ncmds; i++) {
    if (pos + 8 > commandsEnd) {
      throw new Error(`Slice ${arch} truncated load command #${i}`)
    }
    const cmd = buf.readUInt32LE(pos)
    const cmdsize = buf.readUInt32LE(pos + 4)
    if (cmdsize < 8 || pos + cmdsize > commandsEnd) {
      throw new Error(`Slice ${arch} invalid load command #${i} size=${cmdsize}`)
    }

    if (cmd === LC_SEGMENT_64) {
      const nsects = buf.readUInt32LE(pos + 64)
      let spos = pos + 72
      for (let s = 0; s < nsects; s++) {
        const sectOffset = buf.readUInt32LE(spos + 48)
        if (sectOffset > 0 && sectOffset < minSectionOffset) {
          minSectionOffset = sectOffset
        }
        spos += 80
      }
    } else if (DYLIB_CMDS.has(cmd)) {
      const nameOffset = buf.readUInt32LE(pos + 8)
      if (nameOffset >= 24 && nameOffset < cmdsize) {
        const raw = buf.subarray(pos + nameOffset, pos + cmdsize)
        const nul = raw.indexOf(0)
        const name = (nul === -1 ? raw : raw.subarray(0, nul)).toString('utf8')
        dylibMatches.push({ pos, cmd, cmdsize, name })
      }
    }

    pos += cmdsize
  }

  const headerEnd = 32 + sizeofcmds
  const freePadding = minSectionOffset - headerEnd

  return {
    arch,
    offset,
    size,
    ncmds,
    sizeofcmds,
    commandsStart,
    commandsEnd,
    minSectionOffset,
    freePadding,
    dylibMatches,
  }
}

function buildDylibCommand(dylibPath, weak) {
  const pathBuf = Buffer.from(dylibPath, 'utf8')
  const rawLen = 24 + pathBuf.length + 1
  const cmdsize = Math.ceil(rawLen / 8) * 8
  const out = Buffer.alloc(cmdsize, 0)
  out.writeUInt32LE(weak ? LC_LOAD_WEAK_DYLIB : LC_LOAD_DYLIB, 0)
  out.writeUInt32LE(cmdsize, 4)
  out.writeUInt32LE(24, 8)         // dylib.name.offset
  out.writeUInt32LE(2, 12)         // dylib.timestamp
  out.writeUInt32LE(0x00010000, 16) // dylib.current_version (1.0.0)
  out.writeUInt32LE(0x00010000, 20) // dylib.compatibility_version (1.0.0)
  pathBuf.copy(out, 24)
  return out
}

export function inspectMachO(buf, dylibPath) {
  const slices = getSlices(buf).map(s => parseSlice(buf, s))
  return slices.map(s => {
    const found = s.dylibMatches.find(m => m.name === dylibPath)
    return {
      arch: s.arch,
      ncmds: s.ncmds,
      sizeofcmds: s.sizeofcmds,
      freePadding: s.freePadding,
      present: Boolean(found),
      weak: found ? found.cmd === LC_LOAD_WEAK_DYLIB : false,
    }
  })
}

export function injectDylibBuffer(inputBuf, dylibPath, opts = {}) {
  const weak = opts.weak !== false
  const buf = Buffer.from(inputBuf)
  const cmdBuf = buildDylibCommand(dylibPath, weak)
  const slices = getSlices(buf).map(s => parseSlice(buf, s))

  let modified = false
  for (const s of slices) {
    const existing = s.dylibMatches.find(m => m.name === dylibPath)
    if (existing) {
      const desiredCmd = weak ? LC_LOAD_WEAK_DYLIB : LC_LOAD_DYLIB
      if (existing.cmd !== desiredCmd) {
        buf.writeUInt32LE(desiredCmd, existing.pos)
        modified = true
      }
      continue
    }

    if (s.freePadding < cmdBuf.length) {
      throw new Error(
        `Insufficient Mach-O header padding in ${s.arch} slice: ` +
        `need ${cmdBuf.length} bytes, have ${s.freePadding} bytes`,
      )
    }

    // Verify padding region is zeroed so we never clobber unknown metadata
    for (let i = 0; i < cmdBuf.length; i++) {
      if (buf[s.commandsEnd + i] !== 0) {
        throw new Error(`Non-zero byte in Mach-O header padding of ${s.arch} slice at +${i}`)
      }
    }

    cmdBuf.copy(buf, s.commandsEnd)
    buf.writeUInt32LE(s.ncmds + 1, s.offset + 16)
    buf.writeUInt32LE(s.sizeofcmds + cmdBuf.length, s.offset + 20)
    modified = true
  }

  return { buffer: buf, modified, slices: inspectMachO(buf, dylibPath) }
}

export function removeDylibBuffer(inputBuf, dylibPath) {
  const buf = Buffer.from(inputBuf)
  const slices = getSlices(buf).map(s => parseSlice(buf, s))

  let modified = false
  for (const s of slices) {
    const matches = s.dylibMatches
      .filter(m => m.name === dylibPath)
      .sort((a, b) => b.pos - a.pos) // remove from back to front

    if (matches.length === 0) continue

    let ncmds = s.ncmds
    let sizeofcmds = s.sizeofcmds
    let commandsEnd = s.commandsEnd

    for (const m of matches) {
      const tailStart = m.pos + m.cmdsize
      const tailLen = commandsEnd - tailStart
      if (tailLen > 0) {
        buf.copy(buf, m.pos, tailStart, commandsEnd)
      }
      buf.fill(0, commandsEnd - m.cmdsize, commandsEnd)
      ncmds -= 1
      sizeofcmds -= m.cmdsize
      commandsEnd -= m.cmdsize
      modified = true
    }

    buf.writeUInt32LE(ncmds, s.offset + 16)
    buf.writeUInt32LE(sizeofcmds, s.offset + 20)
  }

  return { buffer: buf, modified, slices: inspectMachO(buf, dylibPath) }
}

function writeAtomicPreserveMode(filePath, buf) {
  const st = lstatSync(filePath)
  if (!st.isFile()) {
    throw new Error(`Refusing to rewrite non-regular file: ${filePath}`)
  }
  const mode = st.mode & 0o7777
  const suffix = randomBytes(8).toString('hex')
  const tmpPath = `${filePath}.tpl-tmp.${process.pid}.${suffix}`
  try {
    writeFileSync(tmpPath, buf, { flag: 'wx', mode })
    chmodSync(tmpPath, mode)
    renameSync(tmpPath, filePath)
  } catch (err) {
    try { unlinkSync(tmpPath) } catch {}
    throw err
  }
}

function main() {
  const [, , action, binaryPath, dylibPath, ...rest] = process.argv
  if (!action || !binaryPath || !dylibPath || !['check', 'inject', 'remove'].includes(action)) {
    console.error('Usage: inject-dylib.mjs <check|inject|remove> <binary> <dylib-path> [--strong]')
    process.exit(2)
  }

  const input = readFileSync(binaryPath)
  if (action === 'check') {
    const slices = inspectMachO(input, dylibPath)
    const allPresent = slices.every(s => s.present)
    console.log(JSON.stringify({ allPresent, slices }))
    process.exit(allPresent ? 0 : 1)
  }

  if (action === 'inject') {
    const weak = !rest.includes('--strong')
    const result = injectDylibBuffer(input, dylibPath, { weak })
    if (result.modified) {
      writeAtomicPreserveMode(binaryPath, result.buffer)
    }
    console.log(JSON.stringify({ modified: result.modified, slices: result.slices }))
    return
  }

  if (action === 'remove') {
    const result = removeDylibBuffer(input, dylibPath)
    if (result.modified) {
      writeAtomicPreserveMode(binaryPath, result.buffer)
    }
    console.log(JSON.stringify({ modified: result.modified, slices: result.slices }))
  }
}

const isCli = process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)
if (isCli) {
  main()
}
