# dirt-town-macos-loader

Unofficial macOS Apple Silicon (`arm64`) mod loader, SwiftUI manager GUI, and GitHub release workflow for **Dirt Town**.

## Layout
- `src/loader.cpp` & `src/game_hooks.hpp` — `arm64` constructor `.dylib` and isolated hook definitions.
- `gui/DirtTownLoaderGUI.swift` — SwiftUI manager for `mods/`, `mod.toml` search, Google CSE discovery, GitHub Releases `.zip` + `.sha256` verification, and safe extraction.
- `scripts/Install.command` & `scripts/Uninstall.command` — Backup-preserving installer/uninstaller supporting optional `$1` game path.
- `.github/workflows/release.yml` — Builds the `.dylib` and `DirtTownLoaderGUI.app` on `macos-14`.

## Notes
- Back up saves and game files before installing.
- Ad-hoc signed builds may require `xattr -dr com.apple.quarantine` or **System Settings > Privacy & Security**.
- Never commit game binaries or `.original` backups.
