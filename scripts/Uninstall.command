#!/bin/zsh
set -euo pipefail

DYLIB_NAME="libdirt_town_loader.dylib"
KEEP_BACKUP=0

ARGS=()
for arg in "$@"; do
  if [[ "$arg" == "--keep-backup" ]]; then
    KEEP_BACKUP=1
  else
    ARGS+=("$arg")
  fi
done

resolve_game_dir() {
  if [[ -n "${ARGS[1]:-}" ]]; then
    print -r -- "${ARGS[1]}"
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
    if [[ -f "$candidate" || -f "${candidate}.original" ]]; then
      print -r -- "$candidate"
      return 0
    fi
  done
  return 1
}

GAME_DIR="$(resolve_game_dir)" || {
  echo "Error: No game folder provided." >&2
  exit 1
}

BIN_PATH="$(find_binary "$GAME_DIR")" || {
  echo "Error: Could not find Dirt Town binary or backup in: $GAME_DIR" >&2
  exit 1
}

BACKUP_PATH="${BIN_PATH}.original"
INSTALLED_DYLIB="$GAME_DIR/$DYLIB_NAME"

if [[ -f "$BACKUP_PATH" ]]; then
  cp -p "$BACKUP_PATH" "$BIN_PATH"
  codesign --force --sign - "$BIN_PATH"
  echo "Restored executable from: $BACKUP_PATH"
  if [[ "$KEEP_BACKUP" -eq 0 ]]; then
    rm -f "$BACKUP_PATH"
    echo "Removed backup: $BACKUP_PATH"
  else
    echo "Kept backup: $BACKUP_PATH"
  fi
else
  echo "Warning: No $BACKUP_PATH found; run Steam 'Verify integrity of game files' to be certain the binary is vanilla." >&2
fi

if [[ -f "$INSTALLED_DYLIB" ]]; then
  rm -f "$INSTALLED_DYLIB"
  echo "Removed: $INSTALLED_DYLIB"
fi

echo "Uninstall complete for: $GAME_DIR"
