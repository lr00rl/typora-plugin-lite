/**
 * macOS filesystem implementation.
 *
 * Prefers the in-process `libtpl.dylib` native bridge (`WKScriptMessageHandlerWithReply`)
 * when available: every fs call executes directly via NSFileManager without spawning
 * `/bin/sh` or triggering Typora 1.14.18's `controller.runCommand` approval dialog.
 * Falls back to `bridge.callSync('path.readText', ...)` + `Shell.run` on installs
 * without `libtpl.dylib`.
 */

import type { IFileSystem, FileStats, WalkOptions, DirEntry } from './filesystem.js'
import { callNative, hasNativeBridge } from './native.darwin.js'
import { shell } from './shell.js'
const TAG = '[tpl:fs:darwin]'
let rgBinaryPromise: Promise<string | null> | null = null

async function getRgBinary(): Promise<string | null> {
  if (!rgBinaryPromise) {
    rgBinaryPromise = (async () => {
      try {
        const out = (await shell.run('command -v rg || which rg || true', { timeout: 3000 })).trim()
        if (out) {
          console.log(TAG, 'rg:detected', { binary: out, source: 'PATH' })
          return out
        }
      } catch (err) {
        console.warn(TAG, 'rg:path-detect-failed', err)
      }

      const candidates = [
        '/opt/homebrew/bin/rg',
        '/usr/local/bin/rg',
        '/opt/local/bin/rg',
      ]
      for (const candidate of candidates) {
        try {
          await shell.run(`test -x ${shell.escape(candidate)}`, { timeout: 3000 })
          console.log(TAG, 'rg:detected', { binary: candidate, source: 'fallback' })
          return candidate
        } catch {}
      }

      console.log(TAG, 'rg:detected', { binary: null, source: 'none' })
      return null
    })()
  }
  return rgBinaryPromise
}

class DarwinFileStats implements FileStats {
  constructor(private info: string) {}

  isDirectory(): boolean {
    return this.info.includes('FileType: Directory')
  }

  isFile(): boolean {
    return this.info.includes('FileType: Regular File')
  }

  get mtimeMs(): number | undefined {
    const match = this.info.match(/Modify:\s+(.*)/)
    if (!match?.[1]) return undefined
    return new Date(match[1]).getTime()
  }
}

export class DarwinFS implements IFileSystem {
  private async walkDirWithPython(
    dirpath: string,
    exts: string[],
    ignore: string[],
    maxDepth: number,
    maxFiles: number,
  ): Promise<string[]> {
    const script = [
      'import json',
      'import os',
      'import sys',
      '',
      'root = os.path.abspath(sys.argv[1])',
      'exts = {e.lower() for e in json.loads(sys.argv[2])}',
      'ignore = set(json.loads(sys.argv[3]))',
      'max_depth = int(sys.argv[4])',
      'max_files = int(sys.argv[5])',
      'root_depth = root.rstrip(os.sep).count(os.sep)',
      'count = 0',
      '',
      'for current, dirs, files in os.walk(root):',
      '    depth = current.rstrip(os.sep).count(os.sep) - root_depth',
      '    dirs[:] = [d for d in dirs if d not in ignore and not d.startswith(".")]',
      '    if depth >= max_depth:',
      '        dirs[:] = []',
      '    for name in files:',
      '        if name.startswith("."):',
      '            continue',
      '        if exts and os.path.splitext(name)[1].lower() not in exts:',
      '            continue',
      '        print(os.path.join(current, name))',
      '        count += 1',
      '        if count >= max_files:',
      '            sys.exit(0)',
    ].join('\n')

    const cmd = [
      'python3',
      '-',
      shell.escape(dirpath),
      shell.escape(JSON.stringify(exts)),
      shell.escape(JSON.stringify(ignore)),
      shell.escape(String(maxDepth)),
      shell.escape(String(maxFiles)),
      "<<'PY'",
      script,
      'PY',
    ].join('\n')

    console.log(TAG, 'walkDir:python-cmd', cmd)
    const out = await shell.run(cmd, { timeout: 30_000 })
    const results = out.trim().split('\n').filter(Boolean).slice(0, maxFiles)
    console.log(TAG, 'walkDir:python-done', {
      dirpath,
      count: results.length,
      sample: results.slice(0, 20),
    })
    return results
  }

  exists(filepath: string): Promise<boolean> {
    if (hasNativeBridge()) {
      return callNative<boolean>('fs.exists', { path: filepath }).then(Boolean).catch(() => false)
    }
    return shell.run(`test -e ${shell.escape(filepath)}`)
      .then(() => true)
      .catch(() => false)
  }

  stat(filepath: string): Promise<FileStats> {
    if (hasNativeBridge()) {
      return callNative<{ isDirectory: boolean; isFile: boolean; mtimeMs?: number }>('fs.stat', { path: filepath })
        .then(s => ({
          isDirectory: () => Boolean(s.isDirectory),
          isFile: () => Boolean(s.isFile),
          mtimeMs: s.mtimeMs,
        }))
    }
    // BSD stat needs -f format to produce parseable output;
    // default BSD stat output doesn't contain "FileType:" strings.
    return shell.run(`stat -f 'FileType: %HT%nModify: %Sm' -t '%Y-%m-%d %H:%M:%S' ${shell.escape(filepath)}`)
      .then(out => new DarwinFileStats(out))
  }

  isDirectory(filepath: string): Promise<boolean> {
    if (hasNativeBridge()) {
      return callNative<boolean>('fs.isDirectory', { path: filepath }).then(Boolean).catch(() => false)
    }
    return shell.run(`test -d ${shell.escape(filepath)}`)
      .then(() => true)
      .catch(() => false)
  }

  mkdir(dirpath: string): Promise<void> {
    if (hasNativeBridge()) {
      return callNative<boolean>('fs.mkdir', { path: dirpath }).then(() => {})
    }
    return shell.run(`mkdir -p ${shell.escape(dirpath)}`) as Promise<any>
  }

  list(dirpath: string): Promise<string[]> {
    if (hasNativeBridge()) {
      return callNative<string[]>('fs.list', { path: dirpath })
    }
    return shell.run(`ls ${shell.escape(dirpath)}`)
      .then(out => out.trim().split('\n').filter(Boolean))
  }

  async listEntries(dirpath: string): Promise<DirEntry[]> {
    if (hasNativeBridge()) {
      return callNative<DirEntry[]>('fs.listEntries', { path: dirpath }).catch(() => [])
    }
    // `ls -Ap` is a single call that already answers both questions: -A lists
    // dotfiles without `.`/`..`, and -p suffixes directories with a slash, so
    // no per-entry stat is needed. A symlink to a directory is reported as a
    // file, which is the one thing this trades away.
    const out = await shell.run(`ls -Ap ${shell.escape(dirpath)}`).catch(() => '')
    return out
      .split('\n')
      .map(line => line.replace(/\r$/, ''))
      .filter(Boolean)
      .map(line => line.endsWith('/')
        ? { name: line.slice(0, -1), isDirectory: true }
        : { name: line, isDirectory: false })
  }

  async walkDir(dirpath: string, opts: WalkOptions = {}): Promise<string[]> {
    const exts = opts.exts ?? []
    const ignore = opts.ignore ?? ['.git', 'node_modules', '.obsidian', '.trash']
    const maxDepth = opts.maxDepth ?? 20
    const maxFiles = opts.maxFiles ?? 5000
    console.log(TAG, 'walkDir:start', { dirpath, exts, ignore, maxDepth, maxFiles })

    if (hasNativeBridge()) {
      try {
        const results = await callNative<string[]>('fs.walkDir', {
          path: dirpath,
          exts,
          ignore,
          maxDepth,
          maxFiles,
        })
        console.log(TAG, 'walkDir:native-done', {
          dirpath,
          count: results.length,
          sample: results.slice(0, 20),
        })
        return results
      } catch (err) {
        console.warn(TAG, 'walkDir:native-failed, falling back', { dirpath, err })
      }
    }

    const rgBinary = await getRgBinary()
    if (rgBinary) {
      const rgParts = [shell.escape(rgBinary), '--files']
      for (const ext of exts) {
        rgParts.push('-g', shell.escape(`*${ext}`))
      }
      for (const name of ignore) {
        rgParts.push('-g', shell.escape(`!**/${name}/**`))
      }
      rgParts.push('.')
      const rgCmd = rgParts.join(' ')
      try {
        console.log(TAG, 'walkDir:rg-cmd', rgCmd)
        const out = await shell.run(rgCmd, { cwd: dirpath, timeout: 30_000 })
        const results = out.trim().split('\n').filter(Boolean).slice(0, maxFiles)
        console.log(TAG, 'walkDir:rg-done', {
          dirpath,
          count: results.length,
          sample: results.slice(0, 20),
        })
        return results
      } catch (err) {
        console.error(TAG, 'walkDir:rg-failed', { dirpath, err })
      }
    }

    try {
      return await this.walkDirWithPython(dirpath, exts, ignore, maxDepth, maxFiles)
    } catch (err) {
      console.error(TAG, 'walkDir:python-failed', { dirpath, err })
    }

    // Build a `find` command — much faster than recursive shell.run('ls')
    const parts = ['find', shell.escape(dirpath)]
    // Max depth
    parts.push(`-maxdepth ${maxDepth}`)
    // Prune ignored directories
    if (ignore.length) {
      const pruneExpr = ignore.map(d => `-name ${shell.escape(d)}`).join(' -o ')
      parts.push(`\\( -type d \\( ${pruneExpr} \\) -prune \\)`)
      parts.push('-o')
    }
    // Match files
    parts.push('-type f')
    // Filter by extension
    if (exts.length) {
      const extExpr = exts.map(e => `-name ${shell.escape('*' + e)}`).join(' -o ')
      parts.push(`\\( ${extExpr} \\)`)
    }
    parts.push('-print')
    // Limit output
    parts.push(`| head -n ${maxFiles}`)

    const cmd = parts.join(' ')
    try {
      console.log(TAG, 'walkDir:cmd', cmd)
      const out = await shell.run(cmd, { timeout: 60_000 })
      const results = out.trim().split('\n').filter(Boolean)
      console.log(TAG, 'walkDir:done', {
        dirpath,
        count: results.length,
        sample: results.slice(0, 20),
      })
      return results
    } catch (err) {
      console.error(TAG, 'walkDir:failed', { dirpath, err })
      throw err
    }
  }

  readText(filepath: string): Promise<string> {
    if (hasNativeBridge()) {
      return callNative<string>('fs.readText', { path: filepath })
    }
    return Promise.resolve(this.readTextSync(filepath))
  }

  readTextSync(filepath: string): string {
    return window.bridge!.callSync('path.readText', filepath)
  }

  writeText(filepath: string, text: string): Promise<void> {
    if (hasNativeBridge()) {
      return callNative<boolean>('fs.writeText', { path: filepath, text }).then(() => {})
    }
    return shell.run(`printf '%s' ${shell.escape(text)} > ${shell.escape(filepath)}`) as Promise<any>
  }

  appendText(filepath: string, text: string): Promise<void> {
    if (hasNativeBridge()) {
      return callNative<boolean>('fs.appendText', { path: filepath, text }).then(() => {})
    }
    return shell.run(`printf '%s' ${shell.escape(text)} >> ${shell.escape(filepath)}`) as Promise<any>
  }

  remove(filepath: string): Promise<void> {
    if (hasNativeBridge()) {
      return callNative<boolean>('fs.remove', { path: filepath }).then(() => {})
    }
    return shell.run(`rm -rf ${shell.escape(filepath)}`) as Promise<any>
  }

  copy(src: string, dest: string): Promise<void> {
    if (hasNativeBridge()) {
      return callNative<boolean>('fs.copy', { src, dest }).then(() => {})
    }
    return shell.run(`cp -r ${shell.escape(src)} ${shell.escape(dest)}`) as Promise<any>
  }
}
