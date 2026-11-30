# Changelog

All notable changes to `antigravity-junction-skill-fix` are documented in this file.

## [2.1.0] - 2026-11-28

### Added
- External hidden sidecar state store (`~/.gemini/config/.junction_bridge_state.json`, overridable via `-StateFile` or `$env:ANTIGRAVITY_BRIDGE_STATE_FILE`) for HardLink mode metadata, eliminating `.bridge_meta.json` pollution inside bridged workspace skill folders.
- Automatic migration of legacy v1/v2.0 in-folder `.bridge_meta.json` files into the external state store with cleanup of the legacy file on `Sync`.
- Stale state pruning (`Prune-StaleBridgeStateForParent`) when bridged folders are removed or externally replaced with fresh directory junctions.
- Timestamp-preserving file copy helper (`Copy-FilePreservingTimestamp`) for cross-drive `Copy` fallback mode.
- End-to-end tests (`Test Group 8`) covering zero-pollution legacy migration, `.bridge_meta.json` exclusion, no-op sync idempotency, replaced-junction handling, and stale state pruning.

### Changed
- Excluded `.bridge_meta.json` alongside `.git` from bridging, syncing, and reverse-syncing while leaving any stray upstream `.bridge_meta.json` untouched.
- Made `Sync` strictly idempotent on no-op runs (skips rewriting the external state file when nothing changed).
- Ensured `Status`/`Scan` report externally replaced reparse points as `RawReparsePoint` even if stale state exists.

## [2.0.0] - 2026-11-26

### Added
- **Hybrid Dual-Mode Engine** (`-Mode Auto | Manifest | HardLink`, defaulting to `Auto`):
  - **Manifest Mode** (default for global `~/.gemini/config/skills`): leaves NTFS junctions and symlinks untouched on disk to prevent `TARGET_CONFLICT` with Skills Manager, and maintains `~/.gemini/config/skills.json` (`entries` + `include_only`) backed by hidden `.junction_bridge_manifest.json` tracking while preserving user-authored `inherits`, custom entries, and manual sibling entries.
  - **Hardened HardLink Mode** (default for workspace `.agents/skills`, `.gemini/skills`, and custom `-TargetDir`):
    - Win32 NTFS file-identity verification (`GetFileInformationByHandle`, with `fsutil hardlink list` fallback) to detect and self-heal severed hardlinks after atomic saves while keeping the newer edit.
    - `syncedFiles` manifest tracking so newly created files inside bridged folders reverse-propagate to upstream instead of being pruned (excluding `.git` and `.ego-runner-*` temp files).
    - Unprivileged `SymbolicLink` to `mklink /J` fallback during `-Action Restore`, local file rescue before restore, and upstream `ReadOnly` attribute preservation.
- Automatic migration of legacy v1 global bridged directories back to native directory links on Manifest mode sync.
- End-to-end tests (`Test Groups 6 & 7`) for reverse sync, severed-hardlink self-healing, restore fallback, ReadOnly preservation, and Manifest mode merging/restore.

### Changed
- **Breaking:** Global `~/.gemini/config/skills` defaults to non-destructive `Manifest` mode instead of converting junctions into hardlinked directories.
- Updated `install.ps1` and `scripts/uninstall.ps1` `-Workspace` mode to target workspace `.agents\skills` and `.gemini\skills` explicitly with `-Mode HardLink`.

## [1.0.1] - 2026-11-18

### Added
- SVG plugin icon (`assets/logo.svg`) and asset deployment in `install.ps1`.
- `-Workspace` and `-CustomTargetDir` support in `scripts/uninstall.ps1`, including safe working-directory relocation before deleting the installed plugin directory.
- Upstream version-path change detection and modified-file sync in `scripts/bridge.ps1`.
- Awesome Antigravity Tools badge and compact horizontal Mermaid architecture diagrams in `README.md` and `README.zh-CN.md`.

### Changed
- Aligned `plugin.json` to Antigravity plugin specification (`displayName`, `logo`, structured `author`, `suggestedPrompts`, version `1.0.1`) and updated repository URLs to `wllzhang/antigravity-junction-skill-fix`.

### Fixed
- Honored `-Force` on already-bridged folders and pruned deleted nested subdirectories during `Sync`.
- Fixed `install.ps1` wildcard copy compatibility (`-Path` with `*`).
- Fixed GitHub Actions workflow step shell syntax in `.github/workflows/ci.yml`.

## [1.0.0] - 2026-11-17

### Added
- Initial release of `antigravity-junction-skill-fix`:
  - NTFS hardlink directory bridge engine (`scripts/bridge.ps1`) with multi-hop junction/symlink resolution, circular-link guard, cross-drive `Copy` fallback, and `Scan`/`Bridge`/`Sync`/`Restore`/`Status` actions.
  - Antigravity `SessionStart` hook integration (`hooks.json`, `scripts/run-bridge.cmd`, `-HookMode`).
  - Plugin installer (`install.ps1`), uninstaller (`scripts/uninstall.ps1`), and plugin manifest (`plugin.json`).
  - Automated end-to-end test suite (`tests/bridge.Tests.ps1`) and Windows GitHub Actions CI matrix (`pwsh` and Windows PowerShell 5.1).
  - Bilingual documentation (`README.md`, `README.zh-CN.md`) and MIT license.
