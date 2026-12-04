# macOS native bridge (`libtpl.dylib`)

Starting in Typora 1.14.18 (build 7793), macOS Typora added an unconditional window-modal confirmation sheet ("Allow Typora to run this shell command?") inside `controller.runCommand`. Because `typora-plugin-lite` previously routed `DarwinFS` operations (`exists`, `list`, `stat`, `mkdir`, `writeText`, `remove`, `copy`) and subprocess calls (`rg`, `fzf`, `find`, `remote-control` sidecar launch) through `controller.runCommand`, plugin startup triggered a continuous queue of modal approval dialogs.

To support Typora 1.14.18+ (and speed up macOS filesystem operations across all versions) without running an external background daemon, `typora-plugin-lite` ships an in-process Objective-C dylib (`libtpl.dylib`) loaded directly by Typora.

## How it works

- Source: `packages/native-macos/src/libtpl.m`
- Build output: `dist/native/libtpl.dylib` (universal `arm64` + `x86_64`, `macosx-version-min=12.0`, links only `Foundation`, `WebKit`, and `Security`)
- Injection helper: `packages/installer/lib/inject-dylib.mjs`
- Renderer client: `packages/core/src/platform/native.darwin.ts`

During `./packages/installer/install.sh` (or `repair`):

1. Copies `dist/native/libtpl.dylib` into `Typora.app/Contents/Frameworks/libtpl.dylib`.
2. Saves a backup of the unpatched `Typora` binary to `~/Library/Application Support/abnerworks.Typora/plugins/backups/Typora.orig` (outside the app bundle so `codesign --deep --strict` validates cleanly).
3. Appends one 48-byte `LC_LOAD_WEAK_DYLIB` load command for `@rpath/libtpl.dylib` into the Mach-O header padding of both `arm64` and `x86_64` slices. Using a weak load command ensures Typora still starts even if the dylib is deleted manually.
4. Ad-hoc signs `libtpl.dylib` and `Typora.app`.

At runtime inside Typora:

1. `libtpl.dylib`'s constructor swizzles Apple's public `-[WKWebView initWithFrame:configuration:]` (no Typora-private symbols or offsets).
2. On every `WKWebViewConfiguration`, it registers a `WKScriptMessageHandlerWithReply` named `_tpl`, binds a fresh 192-bit random nonce to that `WKUserContentController`, and injects a `document-start` user script that exposes a one-shot `window.__tplClaimNative()` only when the page is a `file://` URL under Typora's own `Contents/Resources/` directory.
3. `core.js` claims the nonce immediately on load, holds it inside a module closure, and deletes `window.__tplClaimNative`. `_tpl` rejects any message that is not from the main frame, not a `file://` URL under `Contents/Resources/`, or does not match that webview's nonce.
4. `DarwinFS` executes all filesystem operations directly through `NSFileManager` on a concurrent GCD queue (with a 64 MiB regular-file read cap and in-place writes for existing files to preserve symlinks and permissions). `DarwinShell` executes subprocesses via `posix_spawn` (`POSIX_SPAWN_SETPGROUP`) and non-blocking `dispatch_source` pipe readers with a default 30 s timeout and process-group termination on timeout. Typora's own `controller.runCommand` approval dialog remains untouched.

## Security and signing trade-offs

- **Ad-hoc re-signing**: Injecting `LC_LOAD_WEAK_DYLIB` invalidates Typora's Developer ID signature, so `install-macos.sh` ad-hoc re-signs `libtpl.dylib` and `Typora.app` (preserving any existing entitlements) and verifies with `codesign --verify --deep --strict`. Ad-hoc signing is a known trade-off: macOS TCC permissions and Gatekeeper notarization bound to the original Developer ID identity will be reset by the ad-hoc signature.
- **Page-world trust boundary**: Like Electron's `window.reqnode` on Linux and Windows, `window.__tpl.core.platform` is exposed to plugins in the page world for compatibility with the existing IIFE plugin shim. Treat installed plugins and opened Markdown files under the same trust assumptions as Electron Typora.

## Version compatibility

| Target | Status | Notes |
| --- | --- | --- |
| Typora macOS 1.14.18 (build 7793) | Verified | Requires `libtpl.dylib`; fixes the `controller.runCommand` modal sheet loop. |
| Typora macOS 1.x (< 1.14.18) on macOS 12+ | Compatible | Uses `libtpl.dylib` directly when installed; avoids spawning `/bin/sh` for every `fs` call. Also keeps legacy `controller.runCommand` fallback when the dylib is absent. |
| Typora Windows / Linux (Electron) | Unchanged | Uses `NodeFS` and `NodeShell` (`window.reqnode`). `libtpl.dylib` is not built or used. |
| macOS version floor | macOS 12.0+ | Matches Typora 1.14.18's `VersionMin` (12.0) and requires `WKScriptMessageHandlerWithReply` (macOS 11+). |

## Commands

Build (compiles JS bundles plus universal `dist/native/libtpl.dylib` on macOS):

```bash
pnpm build
```

Install or re-apply after a Typora update:

```bash
./packages/installer/install.sh
./packages/installer/install.sh repair
```

Uninstall (removes `tpl/`, `libtpl.dylib`, and the `LC_LOAD_WEAK_DYLIB` load command, then re-signs):

```bash
./packages/installer/install.sh uninstall
```

Verify signature and load command:

```bash
otool -arch arm64 -L /Applications/Typora.app/Contents/MacOS/Typora | grep libtpl
codesign -vvv --deep --strict /Applications/Typora.app
```
