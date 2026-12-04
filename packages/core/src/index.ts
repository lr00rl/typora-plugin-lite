// Core entry point — wires together all subsystems
// Registers on window.__tpl for IIFE-based loading (WKWebView doesn't support file:// ESM)

import { IS_MAC, IS_NODE, getHomedir, platform } from './platform/index.js'
import { claimNativeBridge, getNativeBridgeInfo } from './platform/native.darwin.js'
import { Plugin } from './plugin/plugin.js'
import type { PluginManifest, LoadingStrategy } from './plugin/manifest.js'
import { PluginManager } from './plugin/manager.js'
import { PluginSettings } from './plugin/settings.js'
import { EventBus } from './plugin/events.js'
import { editor } from './editor/api.js'
import { HotkeyManager } from './hotkey/manager.js'
import { PluginCenterPanel } from './ui/plugin-center.js'
import {
  calculateEditorShellGutter,
  canFitEditorReserve,
  findActiveWritingArea,
  getEditorHost,
  measureVisibleEditorHostWidth,
  observeEditorHostResize,
} from './ui/editor-surface.js'
import { CommandRegistry } from './command/registry.js'
import {
  CODEBLOCK_MARKER_CSS,
  detectIndentUnit,
  guideColumnsPerLine,
  indentColumns,
  indentGuideBackground,
  indentGuideColumns,
  splitWhitespace,
} from './codeblock/whitespace.js'

export { IS_MAC, IS_NODE, getHomedir, platform, Plugin, PluginManager, PluginSettings, EventBus, editor, HotkeyManager, PluginCenterPanel, CommandRegistry }
export {
  calculateEditorShellGutter,
  canFitEditorReserve,
  findActiveWritingArea,
  getEditorHost,
  measureVisibleEditorHostWidth,
  observeEditorHostResize,
}
export {
  splitWhitespace,
  indentColumns,
  indentGuideColumns,
  indentGuideBackground,
  CODEBLOCK_MARKER_CSS,
  detectIndentUnit,
  guideColumnsPerLine,
}
export type { WsChunk } from './codeblock/whitespace.js'
export type { PluginManifest, LoadingStrategy }
export type {
  FieldDescriptor,
  SettingsSchema,
  SectionSpec,
  EnumOption,
  ToggleField,
  StringField,
  NumberField,
  EnumField,
  SecretField,
  PathField,
  ResolvedSection,
} from './plugin/settings-schema.js'
export { orderedFields, groupBySection } from './plugin/settings-schema.js'

export interface TplApp {
  platform: typeof platform
  plugins: PluginManager
  events: EventBus
  hotkeys: HotkeyManager
  commands: CommandRegistry
  editor: typeof editor
  pluginCenter: PluginCenterPanel
}

let _app: TplApp | null = null

export function getApp(): TplApp {
  if (!_app) throw new Error('tpl: core not initialized')
  return _app
}

export async function bootstrap(): Promise<TplApp> {
  if (_app) return _app

  const TAG = '[tpl:core]'
  console.log(TAG, 'bootstrapping...')
  console.log(TAG, 'platform:', IS_MAC ? 'macOS (WKWebView)' : 'Win/Linux (Electron)')
  if (IS_MAC) {
    const native = getNativeBridgeInfo()
    console.log(
      TAG,
      'macos native bridge:',
      native ? `libtpl.dylib ${native.version} (pid=${native.pid})` : 'unavailable (falling back to Typora bridge)',
    )
  }
  console.log(TAG, 'baseUrl:', platform.baseUrl)
  console.log(TAG, 'pluginsDir:', platform.pluginsDir)
  console.log(TAG, 'dataDir:', platform.dataDir)

  const events = new EventBus()
  const hotkeys = new HotkeyManager()
  const commands = new CommandRegistry(events)
  const plugins = new PluginManager({ platform, events, hotkeys, editor })
  const pluginCenter = new PluginCenterPanel(plugins, hotkeys)

  // Register Mod+` to toggle Plugin Center
  hotkeys.register('Mod+`', () => pluginCenter.toggle())

  _app = { platform, plugins, events, hotkeys, commands, editor, pluginCenter }

  // Scan and load startup plugins
  await plugins.scanAndLoad()

  const loadedIds = plugins.getManifests().filter(m => plugins.isLoaded(m.id)).map(m => m.id)
  console.log(TAG, 'ready — loaded plugins:', loadedIds)

  // Visual feedback: brief toast so user knows tpl loaded
  showLoadedToast(loadedIds.length)

  return _app
}

/** Show a brief visual toast indicating tpl loaded successfully. */
function showLoadedToast(pluginCount: number): void {
  const toast = document.createElement('div')
  toast.textContent = `tpl: ${pluginCount} plugin${pluginCount !== 1 ? 's' : ''} loaded`
  Object.assign(toast.style, {
    position: 'fixed',
    bottom: '20px',
    right: '20px',
    padding: '8px 16px',
    background: 'rgba(0,0,0,0.7)',
    color: '#fff',
    borderRadius: '6px',
    fontSize: '13px',
    fontFamily: '-apple-system, BlinkMacSystemFont, sans-serif',
    zIndex: '99999',
    transition: 'opacity 0.3s',
    opacity: '0',
    pointerEvents: 'none',
  })
  document.body.appendChild(toast)
  // Fade in
  requestAnimationFrame(() => { toast.style.opacity = '1' })
  // Fade out and remove after 3s
  setTimeout(() => {
    toast.style.opacity = '0'
    setTimeout(() => toast.remove(), 300)
  }, 3000)
}

// Claim the macOS native bridge nonce immediately on script load (before
// Typora renders any user document) so the one-shot window hook is wiped.
if (IS_MAC) {
  claimNativeBridge()
}

// Register on window for IIFE access
// Plugins access core via window.__tpl.core
// NOTE: this list is the SINGLE SOURCE OF TRUTH for the plugin shim —
// scripts/build.ts parses it to generate the @typora-plugin-lite/core import
// shim. Adding an export here automatically exposes it to plugins at runtime.
const coreExports = {
  IS_MAC, IS_NODE, getHomedir, platform, Plugin, PluginManager, PluginSettings,
  EventBus, editor, HotkeyManager, CommandRegistry, getApp, bootstrap,
  splitWhitespace, indentColumns, indentGuideColumns, indentGuideBackground,
  CODEBLOCK_MARKER_CSS, detectIndentUnit, guideColumnsPerLine,
  calculateEditorShellGutter, canFitEditorReserve, findActiveWritingArea, getEditorHost,
  measureVisibleEditorHostWidth, observeEditorHostResize,
}
;(window as any).__tpl = {
  ...((window as any).__tpl || {}),
  bootstrap,
  getApp,
  core: coreExports,
}
