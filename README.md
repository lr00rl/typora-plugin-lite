# typora-plugin-lite (tpl)

`typora-plugin-lite` (`tpl`) is a cross-platform plugin runtime and plugin suite for [Typora](https://typora.io/). It works on both macOS (native Swift/WKWebView) and Windows/Linux (Electron) through a shared platform layer, keeping plugin code identical across operating systems.

> [!WARNING]
> Under active development. Architecture and internal APIs can change between commits.

> [!TIP]
> Twin project: [typora-claude-like-theme](https://github.com/lr00rl/typora-claude-like-theme) is the Typora theme maintained alongside this repository. [`theme-pack`](#theme-pack) installs and syncs it into Typora's official themes folder, and its CSS pairs with `sidenote`, `wider`, `fence-enhance`, and `tree-guides`. Each works standalone; together they deliver the full visual setup.

## Key features

- **Cross-platform runtime**: One plugin API (`platform.fs`, `platform.shell`, `platform.path`, `editor`) running on macOS WKWebView and Windows/Linux Electron.
- **In-process macOS native bridge**: A small universal Objective-C library (`libtpl.dylib`, `arm64` + `x86_64`) loaded via `LC_LOAD_WEAK_DYLIB` provides direct `NSFileManager` I/O and `NSTask` execution over `WKScriptMessageHandlerWithReply`. It avoids Typora 1.14.18+'s modal shell-approval loop, requires no background daemon, and leaves Typora's own `controller.runCommand` guard intact.
- **Micro-kernel and lazy loading**: A small `loader.js` boots `core.js`, which manages plugin discovery, lifecycle state, settings persistence, hotkeys, and a built-in Plugin Center (`Mod+\``).
- **Standard Markdown storage**: Plugin metadata uses YAML frontmatter or HTML comments, keeping notes readable in plain Markdown tools.
- **External user data**: Settings, caches, and logs live outside the Typora app bundle and survive Typora updates (`~/Library/Application Support/abnerworks.Typora/plugins/data/` on macOS, `~/.local/Typora/data/` on Linux, `%APPDATA%\Typora\plugins\data\` on Windows).
- **Session archive CLI**: Standalone `session-archive` command exports Codex and Claude Code JSONL transcripts into clean, private Markdown notes without loading a Typora plugin.

## Architecture

```mermaid
graph TD
    App[Typora App] --> Loader[loader.js - Injected Entry]
    App -->|macOS LC_LOAD_WEAK_DYLIB| Dylib[libtpl.dylib - NSFileManager / NSTask]
    Loader --> Core[core.js - Micro-kernel]
    Core --> Plat[Platform Layer - fs / shell / path]
    Plat -->|macOS _tpl nonce bridge| Dylib
    Plat -->|Win / Linux| Node[Electron reqnode]
    Core --> PM[Plugin Manager - Lifecycle & Settings]
    Core --> UI[Plugin Center & Toast UI]
    Core --> Editor[Editor API - Markdown / Fences]
    PM --> Plugins[12 Built-in Plugins]
```

Plugins never touch `window.bridge`, `window.webkit`, or `window.reqnode` directly. They call `platform.fs`, `platform.shell`, and `platform.path`:

- **macOS**: Uses `libtpl.dylib` over a per-launch nonce-authenticated `WKScriptMessageHandlerWithReply` (`_tpl`) for direct `NSFileManager` file I/O and `NSTask` subprocesses. Falls back to Typora's legacy `bridge.callHandler` if the dylib is not installed. See [docs/macos-native-bridge.md](./docs/macos-native-bridge.md) for architecture and security details.
- **Windows / Linux**: Uses Electron's `window.reqnode` (`fs`, `path`, `child_process`).

## Platform and version compatibility

| Platform / Typora version | Mechanism | Requirements | Notes |
| --- | --- | --- | --- |
| macOS Typora 1.14.18 (build 7793) and later | `loader.js` + `libtpl.dylib` (`LC_LOAD_WEAK_DYLIB`) | macOS 12.0+ (`arm64` / `x86_64`), Xcode CLT (`clang`) to build | Verified live. Avoids the `controller.runCommand` modal confirmation sheet introduced in 1.14.18. |
| macOS Typora 1.x (< 1.14.18) | Same `libtpl.dylib` (with legacy bridge fallback) | macOS 12.0+ | Works universally and replaces shell-per-stat `DarwinFS` calls with native `NSFileManager`. |
| Linux Typora (Electron) | `loader.js` + `window.reqnode` | Node.js 22+ to build | Stores third-party plugins and data under `~/.local/Typora/`. |
| Windows Typora (Electron) | `loader.js` + `window.reqnode` | Node.js 22+ to build, Administrator shell to install | Installs via PowerShell script. |

## Included plugins

| Plugin | Loading | Description |
| --- | --- | --- |
| `code-viewer` | `startup` | Read-only syntax-highlighted viewer for non-Markdown code and text files, sidebar file-tree integration, language switcher, whitespace markers, and indent guides. Never writes back to original files. |
| `fence-enhance` | `startup` | Progressive code-fence initialization, adaptive line-number gutter width, hover copy button, indent guides, and tab markers inside Markdown code blocks. |
| `fuzzy-search` | `startup` + `Mod+.` / `Mod+'` | Quick-open palette with fzf-style ranking, frecency recents, content search (`rg`), and leading-`/` filesystem browsing (`//` reaches `/`). |
| `md-padding` | `startup` | Auto-inserts spacing between CJK and half-width characters. |
| `note-assistant` | `startup` (`Mod+;`) | Related-notes palette, `Alt+Enter` wiki-link insertion, inline `[[wiki-link]]` rendering in the body, and quiet read-only rendering of generated `<!-- note-assistant:index -->` blocks. |
| `remote-control` | `startup` | Loopback-only JSON-RPC WebSocket sidecar for external scripts and agents. See [plugins/remote-control/README.md](./plugins/remote-control/README.md). |
| `sidenote` | `startup` | Renders inline `<span class="sidenote">` as Tufte-style right-margin notes without breaking table horizontal scrolling. |
| `theme-pack` | `startup` | Syncs a GitHub Typora theme pack into Typora's official themes folder without changing your active theme. |
| `title-shift` | `hotkey` (`Mod+Shift+Up/Down`) | Promotes or demotes Markdown heading levels. |
| `trail` | `startup` | Bounded back/forward history (up to 3 steps each way) across visited notes, with quiet floating buttons and `Cmd/Ctrl+Alt+Left/Right`. |
| `tree-guides` | `startup` | Draws sidebar file-tree indent guide lines as one continuous path per folder and highlights the active branch. |
| `wider` | `startup` (`Mod+[` / `Mod+]`) | Cycles editor width between `default`, `wide`, and `full`, automatically reserving the sidenote gutter when `sidenote` is active. |

### Plugin highlights

#### `theme-pack`

The installer writes the default theme pack CSS into Typora's official themes folder (`~/Library/Application Support/abnerworks.Typora/themes` on macOS, `~/.config/Typora/themes` on Linux, `%APPDATA%\Typora\themes` on Windows) so the files appear in Typora's Themes menu on first restart. On subsequent launches, the plugin fetches only the files declared in `theme-pack.json`, never clones the repository, never switches the current theme, and leaves existing symlinks untouched.

A custom theme repository must place a manifest at its root:

```json
{
  "typ": "typora-plugin-lite-theme-pack",
  "version": 1,
  "name": "Claude Like",
  "files": [
    { "path": "claude-like.css" },
    { "path": "claude-like-dark.css" }
  ]
}
```

The default source is [lr00rl/typora-claude-like-theme](https://github.com/lr00rl/typora-claude-like-theme) (saved settings referencing the older `lr00rl/Typora_Claude-Like_Theme` name resolve automatically). You can point Plugin Center to another GitHub URL or `owner/repo` and run `Theme Pack: Sync now`; if the active theme updates, Typora's `#theme_css` link is cache-busted in place.

#### `fuzzy-search` path navigation

- Typing `/` as the first character switches from indexed fuzzy search to live path browsing (`/` is the open workspace root, `//` is `/`, `~/` is home).
- Text after the last `/` filters the parent directory in real time; `Tab` completes the longest common prefix across matches.
- `Enter` drills into folders or opens files, `Backspace` at an empty segment climbs one level, and deleting the leading `/` returns to indexed search.
- Folders sort first and dotfiles stay hidden until the typed segment starts with `.`.

#### `note-assistant` inline rendering

- Renders `[[target|title]]` as clickable links anywhere in the document body without mutating underlying Markdown characters.
- The active block holding the caret reverts to raw Markdown syntax; `Alt`+click places the caret instead of opening the link.
- Targets missing from the index render with a dashed underline.

#### `session-archive` CLI

The standalone `session-archive` tool exports Codex and Claude Code JSONL sessions into private, Typora-friendly Markdown notes, redacting common credentials and home paths and neutralizing active HTML:

```bash
pnpm build
node dist/tools/session-archive/index.mjs codex <session-id> -o session.md
node dist/tools/session-archive/index.mjs claude <session-id> -o session.md
node dist/tools/session-archive/index.mjs codex <session-id> --output-dir ~/Notes/Agents --max-file-size 4MiB
node dist/tools/session-archive/index.mjs codex <session-id> --output-dir ~/Notes/Agents --mode answers
```

Directory output splits long sessions into size-bounded parts with an index note. See [docs/session-archive-tutorial.md](./docs/session-archive-tutorial.md) and [tools/session-archive/README.md](./tools/session-archive/README.md).

## Installation

### Prerequisites

- [Typora](https://typora.io/) installed
- [Node.js](https://nodejs.org/) v22+ and [pnpm](https://pnpm.io/)
- **macOS**: Xcode Command Line Tools (`clang`) to compile the universal `libtpl.dylib` native bridge (`arm64` + `x86_64`)

### 1. Clone and build

```bash
git clone https://github.com/lr00rl/typora-plugin-lite.git
cd typora-plugin-lite
pnpm install
pnpm build
```

On macOS, `pnpm build` compiles both the JS bundles and `dist/native/libtpl.dylib`.

### 2. Install into Typora

Quit Typora first, then run the installer for your OS.

<details open>
<summary><strong>macOS</strong></summary>

```bash
./packages/installer/install.sh
```

Searches `/Applications/Typora.app` and `~/Applications/Typora.app` by default. Specify a custom bundle with `-p`:

```bash
./packages/installer/install.sh -p /path/to/Typora.app
```

What the macOS installer does:
1. Backs up `Contents/Resources/TypeMark/index.html` to `index.html.tpl-backup` and injects `<script src="./tpl/loader.js" defer></script>`.
2. Copies `dist/` bundles and plugin manifests into `Contents/Resources/TypeMark/tpl/`.
3. Installs `dist/native/libtpl.dylib` to `Contents/Frameworks/libtpl.dylib`, backs up the unpatched `Contents/MacOS/Typora` binary to `~/Library/Application Support/abnerworks.Typora/plugins/backups/Typora.orig`, and injects `LC_LOAD_WEAK_DYLIB` (`@rpath/libtpl.dylib`).
4. Ad-hoc signs `libtpl.dylib` and `Typora.app` (cleanly passing `codesign --deep --strict`).
5. Seeds the default theme pack CSS into `~/Library/Application Support/abnerworks.Typora/themes/`.

After a Typora app update, re-apply both the script tag and native bridge with:

```bash
./packages/installer/install.sh repair
```

</details>

<details>
<summary><strong>Linux</strong></summary>

```bash
sudo ./packages/installer/install.sh
```

Searches `/usr/share/typora`, `/usr/local/share/typora`, `/opt/typora`, and `~/.local/share/Typora` (override with `-p /path/to/typora`).

Third-party plugin bundles and persistent plugin data live under `~/.local/Typora/`:

```bash
~/.local/Typora/plugins      # Third-party plugin bundles (manifest.json + main.js)
~/.local/Typora/data         # Settings, caches, logs (created on demand)
```

Legacy `~/plugins/` paths are no longer read or migrated.

</details>

<details>
<summary><strong>Windows</strong></summary>

Run from an elevated **PowerShell (Administrator)** prompt:

```powershell
powershell -ExecutionPolicy Bypass -File packages\installer\bin\install-windows.ps1
```

Searches `C:\Program Files\Typora`, `C:\Program Files (x86)\Typora`, `%LOCALAPPDATA%\Programs\Typora`, and Windows Registry records (override with `-Path "D:\Apps\Typora"`).

</details>

### 3. Verify

Restart Typora and open DevTools (`Option+Command+I` on macOS, `Shift+F12` on Linux/Windows). Confirm `[tpl:loader] done` appears in the console and press `Mod+\`` to open Plugin Center.

On macOS, you can also verify the native bridge and app signature from Terminal:

```bash
otool -arch arm64 -L /Applications/Typora.app/Contents/MacOS/Typora | grep libtpl
codesign -vvv --deep --strict /Applications/Typora.app
```

### Uninstall

Run the uninstaller to revert all app-bundle changes (HTML injection, `tpl/`, and on macOS `libtpl.dylib` plus the `LC_LOAD_WEAK_DYLIB` load command and re-sign):

```bash
# macOS
./packages/installer/install.sh uninstall

# Linux
sudo ./packages/installer/install.sh uninstall
```

```powershell
# Windows (Administrator PowerShell)
powershell -ExecutionPolicy Bypass -File packages\installer\bin\uninstall-windows.ps1
```

User settings under the external data directory are preserved on uninstall.

## Development

```bash
pnpm typecheck     # TypeScript check across all packages and plugins
pnpm test          # Run the node:test unit suite
pnpm build         # Build loader, core, plugins, CLI tools, and macOS libtpl.dylib
pnpm build:watch   # Watch mode for JS/TS bundles
```

## Contributing

Bug reports and pull requests are welcome at [lr00rl/typora-plugin-lite/issues](https://github.com/lr00rl/typora-plugin-lite/issues). Keep changes covered by `pnpm typecheck` and `pnpm test`.

## License

MIT. See [LICENSE](./LICENSE).
