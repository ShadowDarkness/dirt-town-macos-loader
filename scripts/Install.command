#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
DYLIB_NAME="libdirt_town_loader.dylib"

find_dylib() {
  for candidate in \
    "$SCRIPT_DIR/$DYLIB_NAME" \
    "$REPO_ROOT/dist/$DYLIB_NAME" \
    "$REPO_ROOT/$DYLIB_NAME"; do
    if [[ -f "$candidate" ]]; then
      print -r -- "$candidate"
      return 0
    fi
  done
  return 1
}

resolve_game_dir() {
  if [[ -n "${1:-}" ]]; then
    print -r -- "$1"
    return 0
  fi

  for candidate in \
    "$HOME/Library/Application Support/Steam/steamapps/common/Dirt Town" \
    "/Applications/Dirt Town"; do
    if [[ -d "$candidate" ]]; then
      print -r -- "$candidate"
      return 0
    fi
  done

  print -n "Enter Dirt Town folder path (or drag & drop): "
  read -r input_path
  input_path="${input_path//\'/}"
  input_path="${input_path//\"/}"
  input_path="$(print -r -- "$input_path" | xargs)"
  [[ -n "$input_path" ]] && print -r -- "$input_path"
}

find_binary() {
  local dir="$1"
  for candidate in \
    "$dir/Dirt Town" \
    "$dir/Dirt Town.app/Contents/MacOS/Dirt Town" \
    "$dir/dirttown"; do
    if [[ -f "$candidate" ]]; then
      print -r -- "$candidate"
      return 0
    fi
  done
  return 1
}

DYLIB_SRC="$(find_dylib)" || {
  echo "Error: Could not find $DYLIB_NAME next to script or in dist/." >&2
  exit 1
}

GAME_DIR="$(resolve_game_dir "${1:-}")" || {
  echo "Error: No game folder provided." >&2
  exit 1
}

if [[ ! -d "$GAME_DIR" ]]; then
  echo "Error: Game folder does not exist: $GAME_DIR" >&2
  exit 1
fi

BIN_PATH="$(find_binary "$GAME_DIR")" || {
  echo "Error: Could not find a Dirt Town executable inside: $GAME_DIR" >&2
  exit 1
}

BACKUP_PATH="${BIN_PATH}.original"
MODS_DIR="$GAME_DIR/mods"
INSTALLED_DYLIB="$GAME_DIR/$DYLIB_NAME"
LOG_FILE="$MODS_DIR/modloader.log"

mkdir -p "$MODS_DIR"

if [[ ! -f "$BACKUP_PATH" ]]; then
  cp -p "$BIN_PATH" "$BACKUP_PATH"
  echo "Created backup: $BACKUP_PATH"
else
  echo "Preserving existing backup: $BACKUP_PATH"
fi

cp -p "$BACKUP_PATH" "$BIN_PATH"
cp -f "$DYLIB_SRC" "$INSTALLED_DYLIB"
xattr -dr com.apple.quarantine "$INSTALLED_DYLIB" 2>/dev/null || true

if command -v insert_dylib >/dev/null 2>&1; then
  TMP_BIN="${BIN_PATH}.patched"
  insert_dylib --inplace --no-strip-codesig --all-yes "@executable_path/$DYLIB_NAME" "$BIN_PATH"
  [[ -f "$TMP_BIN" ]] && mv -f "$TMP_BIN" "$BIN_PATH"
else
  echo "Note: No Mach-O injector found (e.g. insert_dylib); copied $DYLIB_NAME to $INSTALLED_DYLIB without altering load commands."
fi

codesign --force --sign - "$INSTALLED_DYLIB"
codesign --force --sign - "$BIN_PATH"

{
  echo "[install] $(date -u '+%Y-%m-%dT%H:%M:%SZ') game_dir=$GAME_DIR"
  echo "[install] binary=$BIN_PATH backup=$BACKUP_PATH dylib=$INSTALLED_DYLIB"
} >> "$LOG_FILE"

echo "Installed loader for: $GAME_DIR"
