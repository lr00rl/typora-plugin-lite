#!/usr/bin/env bash
set -euo pipefail

# ============================================================================
# typora-plugin-lite · macOS uninstaller
# ============================================================================

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
info()  { printf "${CYAN}[info]${NC}  %s\n" "$1"; }
ok()    { printf "${GREEN}[ok]${NC}    %s\n" "$1"; }
warn()  { printf "${YELLOW}[warn]${NC}  %s\n" "$1"; }
err()   { printf "${RED}[error]${NC} %s\n" "$1" >&2; }

TYPORA_PATH=""
SILENT=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    -p|--path) TYPORA_PATH="$2"; shift 2 ;;
    --silent)  SILENT=true; shift ;;
    -h|--help)
      echo "Usage: uninstall-macos.sh [-p|--path /Applications/Typora.app] [--silent]"
      exit 0 ;;
    *) err "Unknown option: $1"; exit 1 ;;
  esac
done

# --- find Typora.app -------------------------------------------------------
find_typora() {
  local candidates=("/Applications/Typora.app" "$HOME/Applications/Typora.app")
  for c in "${candidates[@]}"; do
    [[ -d "$c" ]] && echo "$c" && return
  done
  return 1
}

if [[ -z "$TYPORA_PATH" ]]; then
  TYPORA_PATH=$(find_typora) || { err "Cannot find Typora.app. Use -p to specify."; exit 1; }
fi

# --- find index.html -------------------------------------------------------
find_html() {
  local candidates=(
    "$TYPORA_PATH/Contents/Resources/TypeMark/index.html"
    "$TYPORA_PATH/Contents/Resources/appsrc/index.html"
    "$TYPORA_PATH/Contents/Resources/app/index.html"
  )
  for c in "${candidates[@]}"; do
    [[ -f "$c" ]] && echo "$c" && return
  done
  return 1
}

HTML_FILE=$(find_html) || { err "Cannot find Typora index.html"; exit 1; }
HTML_DIR="$(dirname "$HTML_FILE")"
info "Found HTML: $HTML_FILE"

# --- restore from backup or remove script tag -------------------------------
BACKUP_FILE="${HTML_FILE}.tpl-backup"
if [[ -f "$BACKUP_FILE" ]]; then
  cp "$BACKUP_FILE" "$HTML_FILE"
  rm "$BACKUP_FILE"
  ok "Restored from backup"
else
  # Remove injected script tag
  SCRIPT_TAG='<script src="./tpl/loader.js" defer></script>'
  if grep -qF "$SCRIPT_TAG" "$HTML_FILE"; then
    sed -i '' "s|${SCRIPT_TAG}||g" "$HTML_FILE"
    ok "Script tag removed"
  else
    info "No injected script tag found"
  fi
fi

# --- remove tpl/ directory --------------------------------------------------
TPL_DIR="$HTML_DIR/tpl"
if [[ -d "$TPL_DIR" ]]; then
  rm -rf "$TPL_DIR"
  ok "Removed $TPL_DIR"
fi

# --- remove macOS native bridge (libtpl.dylib + load command) ---------------
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
INJECT_DYLIB_SCRIPT="$SCRIPT_DIR/../lib/inject-dylib.mjs"
BIN_FILE="$TYPORA_PATH/Contents/MacOS/Typora"
DATA_BACKUP="$HOME/Library/Application Support/abnerworks.Typora/plugins/backups/Typora.orig"
DATA_BACKUP_META="$HOME/Library/Application Support/abnerworks.Typora/plugins/backups/Typora.orig.meta"
LEGACY_BACKUP="${BIN_FILE}.tpl-backup"
DYLIB_FILE="$TYPORA_PATH/Contents/Frameworks/libtpl.dylib"

rm -f "$LEGACY_BACKUP"
if [[ -f "$BIN_FILE" ]]; then
  REMOVED=false
  if [[ -f "$INJECT_DYLIB_SCRIPT" ]]; then
    NODE_BIN=$(command -v node 2>/dev/null || true)
    if [[ -z "$NODE_BIN" && -x /opt/homebrew/bin/node ]]; then NODE_BIN=/opt/homebrew/bin/node; fi
    if [[ -z "$NODE_BIN" && -x /usr/local/bin/node ]]; then NODE_BIN=/usr/local/bin/node; fi
    if [[ -n "$NODE_BIN" ]]; then
      if "$NODE_BIN" "$INJECT_DYLIB_SCRIPT" remove "$BIN_FILE" "@rpath/libtpl.dylib" >/dev/null; then
        if ! "$NODE_BIN" "$INJECT_DYLIB_SCRIPT" check "$BIN_FILE" "@rpath/libtpl.dylib" >/dev/null 2>&1; then
          REMOVED=true
          ok "Removed @rpath/libtpl.dylib load command"
        fi
      fi
    fi
  fi

  if [[ "$REMOVED" == true ]]; then
    rm -f "$DATA_BACKUP" "$DATA_BACKUP_META"
  elif [[ -f "$DATA_BACKUP" && -f "$DATA_BACKUP_META" ]]; then
    CUR_VER=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$TYPORA_PATH/Contents/Info.plist" 2>/dev/null || echo "unknown")
    SAVED_VER=$(awk -F= '$1=="version"{print $2}' "$DATA_BACKUP_META" 2>/dev/null || true)
    SAVED_SHA=$(awk -F= '$1=="sha256"{print $2}' "$DATA_BACKUP_META" 2>/dev/null || true)
    ACTUAL_SHA=$(shasum -a 256 "$DATA_BACKUP" | awk '{print $1}')
    if [[ -n "$SAVED_SHA" && "$SAVED_SHA" == "$ACTUAL_SHA" && "$SAVED_VER" == "$CUR_VER" ]]; then
      cp -p "$DATA_BACKUP" "$BIN_FILE"
      rm -f "$DATA_BACKUP" "$DATA_BACKUP_META"
      ok "Restored verified Typora binary from backup (build $CUR_VER)"
    else
      err "Failed to remove @rpath/libtpl.dylib and backup did not pass version/hash verification. Leaving backup at $DATA_BACKUP."
      exit 1
    fi
  fi
fi

if [[ -f "$DYLIB_FILE" ]]; then
  rm -f "$DYLIB_FILE"
  ok "Removed $DYLIB_FILE"
fi

if ! codesign -f -s - "$TYPORA_PATH"; then
  err "Failed to re-sign $TYPORA_PATH"
  exit 1
fi
xattr -cr "$TYPORA_PATH" 2>/dev/null || true
if ! codesign --verify --deep --strict "$TYPORA_PATH" 2>&1; then
  err "Code signature verification failed for $TYPORA_PATH"
  exit 1
fi

echo ""
ok "typora-plugin-lite uninstalled successfully!"
info "Restart Typora to complete."
echo ""
