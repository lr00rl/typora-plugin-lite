#!/usr/bin/env bash
set -euo pipefail

# ============================================================================
# typora-plugin-lite · macOS installer
# Supports: install (default), repair, uninstall
# ============================================================================

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
info()  { printf "${CYAN}[info]${NC}  %s\n" "$1"; }
ok()    { printf "${GREEN}[ok]${NC}    %s\n" "$1"; }
warn()  { printf "${YELLOW}[warn]${NC}  %s\n" "$1"; }
err()   { printf "${RED}[error]${NC} %s\n" "$1" >&2; }

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
INSTALLER_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
DIST_DIR="$(cd "$INSTALLER_DIR/../../dist" 2>/dev/null && pwd || echo "")"
PLUGINS_SRC="$(cd "$INSTALLER_DIR/../../plugins" 2>/dev/null && pwd || echo "")"
NATIVE_SRC="$(cd "$INSTALLER_DIR/../../packages/native-macos/src" 2>/dev/null && pwd || echo "")"
INJECT_DYLIB_SCRIPT="$INSTALLER_DIR/lib/inject-dylib.mjs"
DYLIB_INSTALL_NAME="@rpath/libtpl.dylib"
# shellcheck source=../lib/plugin-artifacts.sh
source "$SCRIPT_DIR/../lib/plugin-artifacts.sh"
DATA_DIR="$HOME/Library/Application Support/abnerworks.Typora/plugins"

TYPORA_PATH=""
COMMAND="install"
SILENT=false

# --- parse arguments -------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    -p|--path)   TYPORA_PATH="$2"; shift 2 ;;
    --silent)    SILENT=true; shift ;;
    install|repair|uninstall) COMMAND="$1"; shift ;;
    -h|--help)
      echo "Usage: install-macos.sh [install|repair|uninstall] [-p /Applications/Typora.app] [--silent]"
      exit 0 ;;
    *) err "Unknown option: $1"; exit 1 ;;
  esac
done

# --- find Typora.app -------------------------------------------------------
find_typora() {
  local candidates=(
    "/Applications/Typora.app"
    "$HOME/Applications/Typora.app"
  )
  for c in "${candidates[@]}"; do
    [[ -d "$c" ]] && echo "$c" && return
  done
  return 1
}

if [[ -z "$TYPORA_PATH" ]]; then
  TYPORA_PATH=$(find_typora) || {
    err "Cannot find Typora.app. Please specify with -p /path/to/Typora.app"
    exit 1
  }
fi
[[ -d "$TYPORA_PATH" ]] || { err "Path does not exist: $TYPORA_PATH"; exit 1; }
info "Found Typora: $TYPORA_PATH"

# --- find index.html -------------------------------------------------------
RESOURCES="$TYPORA_PATH/Contents/Resources"
HTML_DIR="" ; HTML_FILE=""
for candidate in "$RESOURCES/TypeMark" "$RESOURCES/appsrc" "$RESOURCES/app"; do
  if [[ -f "$candidate/index.html" ]]; then
    HTML_DIR="$candidate"
    HTML_FILE="$candidate/index.html"
    break
  fi
done
[[ -n "$HTML_FILE" ]] || { err "Cannot find Typora index.html under $RESOURCES"; exit 1; }
info "Found HTML: $HTML_FILE"

# --- script tag & anchor candidates ----------------------------------------
SCRIPT_TAG='<script src="./tpl/loader.js" defer></script>'
ANCHOR_CANDIDATES=(
  '<script src="./appsrc/main.js" defer></script>'
  '<script src="./appsrc/main.js" aria-hidden="true" defer></script>'
  '<script src="./app/main.js" defer></script>'
  '<script src="./app/main.js" aria-hidden="true" defer></script>'
)

# --- helpers ----------------------------------------------------------------
inject_script() {
  if grep -qF 'tpl/loader.js' "$HTML_FILE" 2>/dev/null; then
    info "Script tag already present, skipping injection"
    return
  fi

  # Try anchor-based injection (after Typora's main.js)
  local injected=false
  for anchor in "${ANCHOR_CANDIDATES[@]}"; do
    if grep -qF "$anchor" "$HTML_FILE" 2>/dev/null; then
      local esc_anchor esc_tag
      esc_anchor=$(printf '%s' "$anchor" | sed 's/[&/\]/\\&/g')
      esc_tag=$(printf '%s' "$SCRIPT_TAG" | sed 's/[&/\]/\\&/g')
      sed -i '' "s|${esc_anchor}|${esc_anchor}\n\t${esc_tag}|" "$HTML_FILE"
      ok "Injected script tag after: $anchor"
      injected=true
      break
    fi
  done

  if [[ "$injected" != true ]]; then
    sed -i '' "s|</body>|${SCRIPT_TAG}\n</body>|" "$HTML_FILE"
    ok "Injected script tag before </body> (fallback)"
  fi
}

remove_script() {
  if grep -qF 'tpl/loader.js' "$HTML_FILE" 2>/dev/null; then
    sed -i '' '/tpl\/loader\.js/d' "$HTML_FILE"
    ok "Removed script tag"
  else
    info "No script tag to remove"
  fi
}

backup_html() {
  local backup="${HTML_FILE}.tpl-backup"
  if [[ ! -f "$backup" ]]; then
    cp "$HTML_FILE" "$backup"
    ok "Backup created: $backup"
  else
    info "Backup already exists"
  fi
}

codesign_app() {
  local dylib="$TYPORA_PATH/Contents/Frameworks/libtpl.dylib"
  local ent_tmp=""
  info "Re-signing Typora.app (ad-hoc)..."

  # Preserve existing entitlements if the bundle had any.
  ent_tmp=$(mktemp -t tpl-entitlements)
  if codesign -d --entitlements :- "$TYPORA_PATH" >"$ent_tmp" 2>/dev/null && [[ -s "$ent_tmp" ]]; then
    :
  else
    rm -f "$ent_tmp"
    ent_tmp=""
  fi

  if [[ -f "$dylib" ]]; then
    if ! codesign -f -s - "$dylib"; then
      [[ -n "$ent_tmp" ]] && rm -f "$ent_tmp"
      err "Failed to sign $dylib"
      return 1
    fi
  fi

  local sign_rc=0
  if [[ -n "$ent_tmp" ]]; then
    codesign -f -s - --entitlements "$ent_tmp" "$TYPORA_PATH" || sign_rc=$?
    rm -f "$ent_tmp"
  else
    codesign -f -s - "$TYPORA_PATH" || sign_rc=$?
  fi
  if [[ "$sign_rc" -ne 0 ]]; then
    err "Failed to re-sign $TYPORA_PATH (exit $sign_rc)"
    return 1
  fi

  xattr -cr "$TYPORA_PATH" 2>/dev/null || true

  if ! codesign --verify --deep --strict "$TYPORA_PATH" 2>&1; then
    err "Code signature verification failed for $TYPORA_PATH"
    return 1
  fi
  ok "Typora re-signed and verified"
}

app_bundle_version() {
  /usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$TYPORA_PATH/Contents/Info.plist" 2>/dev/null || echo "unknown"
}

find_node() {
  local node_bin
  node_bin=$(command -v node 2>/dev/null || true)
  if [[ -n "$node_bin" ]]; then
    echo "$node_bin"
    return 0
  fi
  for candidate in /opt/homebrew/bin/node /usr/local/bin/node; do
    if [[ -x "$candidate" ]]; then
      echo "$candidate"
      return 0
    fi
  done
  return 1
}

install_native_bridge() {
  local bin="$TYPORA_PATH/Contents/MacOS/Typora"
  local fw_dir="$TYPORA_PATH/Contents/Frameworks"
  local dest="$fw_dir/libtpl.dylib"
  local src_dylib="${DIST_DIR:+$DIST_DIR/native/libtpl.dylib}"

  if [[ ! -f "$bin" ]]; then
    warn "Typora binary not found at $bin; skipping native bridge"
    return 0
  fi

  if [[ -z "$src_dylib" || ! -f "$src_dylib" ]]; then
    if [[ -n "$NATIVE_SRC" && -f "$NATIVE_SRC/libtpl.m" ]] && xcrun -f clang >/dev/null 2>&1; then
      info "Compiling libtpl.dylib from source..."
      mkdir -p "$fw_dir"
      xcrun --sdk macosx clang -arch arm64 -arch x86_64 -mmacosx-version-min=12.0 -fobjc-arc -O2 \
        -dynamiclib -framework Foundation -framework WebKit -framework Security \
        -install_name "$DYLIB_INSTALL_NAME" \
        -o "$dest" "$NATIVE_SRC/libtpl.m"
    else
      err "libtpl.dylib not found in dist/native/ and clang/source unavailable; run 'pnpm build' first."
      exit 1
    fi
  else
    mkdir -p "$fw_dir"
    cp "$src_dylib" "$dest"
  fi
  ok "Native bridge installed: $dest"

  local node_bin
  node_bin=$(find_node) || {
    err "Node.js is required to inject LC_LOAD_WEAK_DYLIB into $bin"
    exit 1
  }
  [[ -f "$INJECT_DYLIB_SCRIPT" ]] || {
    err "Missing helper script: $INJECT_DYLIB_SCRIPT"
    exit 1
  }

  local backup_dir="$DATA_DIR/backups"
  local backup="$backup_dir/Typora.orig"
  local backup_meta="$backup_dir/Typora.orig.meta"
  local cur_ver
  cur_ver=$(app_bundle_version)
  mkdir -p "$backup_dir"
  chmod 700 "$backup_dir" 2>/dev/null || true

  # Migrate any legacy in-bundle backup out of Contents/MacOS/ so codesign --deep
  # does not see an unsigned Mach-O sibling inside the app bundle.
  if [[ -f "${bin}.tpl-backup" ]]; then
    if [[ ! -f "$backup" ]]; then
      mv "${bin}.tpl-backup" "$backup"
      ok "Moved binary backup out of bundle to: $backup"
    else
      rm -f "${bin}.tpl-backup"
    fi
  fi

  # Refresh backup whenever the on-disk binary is unpatched (fresh install or Typora update).
  if ! "$node_bin" "$INJECT_DYLIB_SCRIPT" check "$bin" "$DYLIB_INSTALL_NAME" >/dev/null 2>&1; then
    cp -p "$bin" "$backup"
    local sha
    sha=$(shasum -a 256 "$backup" | awk '{print $1}')
    printf 'version=%s\nsha256=%s\n' "$cur_ver" "$sha" > "$backup_meta"
    chmod 600 "$backup" "$backup_meta" 2>/dev/null || true
    ok "Binary backup created: $backup (build $cur_ver)"
  fi

  "$node_bin" "$INJECT_DYLIB_SCRIPT" inject "$bin" "$DYLIB_INSTALL_NAME" >/dev/null
  ok "Injected LC_LOAD_WEAK_DYLIB ($DYLIB_INSTALL_NAME) into $bin"
}

remove_native_bridge() {
  local bin="$TYPORA_PATH/Contents/MacOS/Typora"
  local backup="$DATA_DIR/backups/Typora.orig"
  local backup_meta="$DATA_DIR/backups/Typora.orig.meta"
  local legacy_backup="${bin}.tpl-backup"
  local dylib="$TYPORA_PATH/Contents/Frameworks/libtpl.dylib"

  rm -f "$legacy_backup"

  if [[ -f "$bin" ]]; then
    local node_bin removed=false
    node_bin=$(find_node 2>/dev/null || true)
    if [[ -n "$node_bin" && -f "$INJECT_DYLIB_SCRIPT" ]]; then
      if "$node_bin" "$INJECT_DYLIB_SCRIPT" remove "$bin" "$DYLIB_INSTALL_NAME" >/dev/null; then
        if ! "$node_bin" "$INJECT_DYLIB_SCRIPT" check "$bin" "$DYLIB_INSTALL_NAME" >/dev/null 2>&1; then
          removed=true
          ok "Removed $DYLIB_INSTALL_NAME load command from $bin"
        fi
      fi
    fi

    if [[ "$removed" == true ]]; then
      rm -f "$backup" "$backup_meta"
    elif [[ -f "$backup" && -f "$backup_meta" ]]; then
      local cur_ver saved_ver saved_sha actual_sha
      cur_ver=$(app_bundle_version)
      saved_ver=$(awk -F= '$1=="version"{print $2}' "$backup_meta" 2>/dev/null || true)
      saved_sha=$(awk -F= '$1=="sha256"{print $2}' "$backup_meta" 2>/dev/null || true)
      actual_sha=$(shasum -a 256 "$backup" | awk '{print $1}')
      if [[ -n "$saved_sha" && "$saved_sha" == "$actual_sha" && "$saved_ver" == "$cur_ver" ]]; then
        cp -p "$backup" "$bin"
        rm -f "$backup" "$backup_meta"
        ok "Restored verified Typora binary from backup (build $cur_ver)"
      else
        err "Could not remove $DYLIB_INSTALL_NAME in-place and backup failed integrity/version check (backup=$saved_ver, app=$cur_ver). Keeping backup at $backup."
        return 1
      fi
    else
      warn "Could not verify removal of $DYLIB_INSTALL_NAME from $bin; keeping any backup intact"
    fi
  fi

  if [[ -f "$dylib" ]]; then
    rm -f "$dylib"
    ok "Removed $dylib"
  fi
}

copy_dist() {
  if [[ -z "$DIST_DIR" ]] || [[ ! -d "$DIST_DIR" ]]; then
    err "dist/ not found. Run 'pnpm build' first."
    exit 1
  fi

  local tpl="$HTML_DIR/tpl"
  mkdir -p "$tpl/plugins"

  # Clean stale builtin plugins (preserve user-installed third-party plugins)
  local manifest="$DIST_DIR/builtin-plugins.json"
  if [[ -f "$manifest" ]]; then
    # Also clean plugins listed in the OLD manifest (handles renames/removals)
    local old_manifest="$tpl/builtin-plugins.json"
    for mf in "$manifest" "$old_manifest"; do
      if [[ -f "$mf" ]]; then
        # Parse JSON array: ["foo","bar"] -> one safe plugin name per line
        local name
        while IFS= read -r name; do
          [[ "$name" =~ ^[A-Za-z0-9._-]+$ && "$name" != "." && "$name" != ".." ]] || continue
          if [[ -d "$tpl/plugins/$name" ]]; then
            rm -rf "${tpl:?}/plugins/$name"
          fi
        done < <(python3 -c "import json,sys; [print(n) for n in json.load(open(sys.argv[1])) if isinstance(n, str)]" "$mf" 2>/dev/null || true)
      fi
    done
  fi

  # Copy core files
  cp "$DIST_DIR/loader.js"     "$tpl/"
  cp "$DIST_DIR/loader.js.map" "$tpl/" 2>/dev/null || true
  cp "$DIST_DIR/core.js"       "$tpl/"
  cp "$DIST_DIR/core.js.map"   "$tpl/" 2>/dev/null || true

  # Copy builtin-plugins.json for next upgrade's cleanup
  if [[ -f "$manifest" ]]; then
    cp "$manifest" "$tpl/"
  fi

  # Copy plugin bundles
  if [[ -d "$DIST_DIR/plugins" ]]; then
    cp -R "$DIST_DIR/plugins/"* "$tpl/plugins/" 2>/dev/null || true
  fi
  overlay_plugin_manifests "$tpl" "$PLUGINS_SRC"
  write_builtin_plugins_json "$tpl" "$PLUGINS_SRC"
  assert_installed_plugin_manifests "$tpl/plugins" || exit 1

  ok "Plugin files copied to $tpl"

  mkdir -p "$DATA_DIR/data"
  ok "Data directory: $DATA_DIR/data"
}

# --- commands ---------------------------------------------------------------
cmd_install() {
  ok "=== typora-plugin-lite · macOS install ==="
  backup_html
  copy_dist
  inject_script
  install_native_bridge
  codesign_app
  seed_theme_pack "$INSTALLER_DIR/lib/seed-theme-pack.mjs"
  echo ""
  ok "Installation complete! Restart Typora to activate."
  info "Runtime: $HTML_DIR/tpl/"
  info "Native:  $TYPORA_PATH/Contents/Frameworks/libtpl.dylib"
  info "Data:    $DATA_DIR/data/"
}

cmd_repair() {
  ok "=== typora-plugin-lite · macOS repair ==="
  copy_dist
  inject_script
  install_native_bridge
  codesign_app
  seed_theme_pack "$INSTALLER_DIR/lib/seed-theme-pack.mjs"
  ok "Repair complete!"
}

cmd_uninstall() {
  ok "=== typora-plugin-lite · macOS uninstall ==="
  remove_script
  if [[ -d "$HTML_DIR/tpl" ]]; then
    rm -rf "$HTML_DIR/tpl"
    ok "Removed $HTML_DIR/tpl/"
  fi
  remove_native_bridge
  codesign_app
  echo ""
  ok "Uninstall complete!"
  info "Data preserved at: $DATA_DIR"
  info "To fully remove: rm -rf \"$DATA_DIR\""
}

# --- dispatch ---------------------------------------------------------------
case "$COMMAND" in
  install)   cmd_install ;;
  repair)    cmd_repair ;;
  uninstall) cmd_uninstall ;;
  *) err "Unknown command: $COMMAND"; exit 1 ;;
esac
