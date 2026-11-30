# AGENTS.md

Canonical guidance for AI agents and contributors working in `antigravity-junction-skill-fix`.

## 1. Repository Overview

Windows-only Antigravity plugin and standalone PowerShell CLI resolving Go 1.23+ (`fs.ModeIrregular`) skill discovery failures for NTFS Directory Junctions (`mklink /J`) and Directory Symlinks (`mklink /D`).

| Path | Role |
| --- | --- |
| `scripts/bridge.ps1` | Core dual-mode engine (`Scan`, `Bridge`, `Sync`, `Restore`, `Status`, `-HookMode`). |
| `scripts/run-bridge.cmd` | `SessionStart` hook entrypoint; prefers `pwsh`, falls back to `powershell`. |
| `scripts/uninstall.ps1` | Restores bridged directories/manifests (unless `-KeepBridges`) and removes plugin files. |
| `install.ps1` | Copies sibling repo files (`plugin.json`, `hooks.json`, `LICENSE`, `assets/`, `scripts/`) into the plugin directory and runs an initial bridge pass. |
| `hooks.json` | Registers the `SessionStart` command hook (`cmd.exe /c scripts\run-bridge.cmd`, timeout `15`s). |
| `plugin.json` | Antigravity plugin metadata and canonical package version. |
| `tests/bridge.Tests.ps1` | End-to-end integration test suite (sandboxed in `tests/temp_test_sandbox`). |
| `.github/workflows/ci.yml` | Windows CI matrix testing both `pwsh` and Windows PowerShell 5.1. |

## 2. Architecture: Hybrid Dual-Mode Engine (`scripts/bridge.ps1`)

`-Mode Auto` (default) selects the strategy per target directory via `Resolve-EffectiveMode`:

### `Manifest` Mode — Global Skills (`~/.gemini/config/skills`)
- Leaves NTFS junctions and directory symlinks untouched on disk to remain compatible with `skills-manager-cli` (no `TARGET_CONFLICT`).
- Maintains sibling `~/.gemini/config/skills.json` (`entries` + `include_only`) and tracks plugin-managed leaves in hidden `~/.gemini/config/.junction_bridge_manifest.json`.
- Preserves user-authored `inherits`, unrestricted entries, custom entries, and manual sibling skills sharing the same parent directory.
- Auto-migrates legacy v1 global bridged folders back to native reparse points before regenerating the manifest.

### `HardLink` Mode — Workspace (`.agents/skills`, `.gemini/skills`) & Custom Targets
- Converts directory reparse points into real directories (`d----`) populated with zero-copy NTFS hardlinks on the same volume, or timestamp-preserving file copies (`Copy-FilePreservingTimestamp`) across drives.
- **External State Store (Zero-Pollution Invariant):**
  - All HardLink bridge metadata lives in hidden `~/.gemini/config/.junction_bridge_state.json` (overridable via `-StateFile` or `$env:ANTIGRAVITY_BRIDGE_STATE_FILE`).
  - **Never** write `.bridge_meta.json` inside bridged skill folders; legacy v1/v2.0 in-folder `.bridge_meta.json` files are migrated into the external state store and removed on `Sync`.
  - `.git` and `.bridge_meta.json` are always excluded from bridging, syncing, and reverse-syncing; transient `.ego-runner-*` files are ignored.
- **Self-Healing, Reverse Sync & Idempotency:**
  - Uses Win32 `GetFileInformationByHandle` (`BridgeNtfsUtil`, with `fsutil hardlink list` fallback) to detect severed hardlinks (e.g., atomic saves) and heal them while preserving the newer timestamp.
  - Uses `syncedFiles` to reverse-propagate newly created files in bridged folders back to upstream instead of pruning them.
  - Skips rewriting the external state file on no-op syncs and prunes stale state entries (`Prune-StaleBridgeStateForParent`) when bridged directories are deleted or replaced externally with fresh junctions.
  - `-Action Restore` rescues untracked local files to upstream, preserves upstream `ReadOnly` attributes (`Remove-BridgeContentsSafe`), and falls back from `mklink /D` (`SymbolicLink`) to `mklink /J` when unprivileged.

## 3. Canonical Test Commands

Run **both** PowerShell runtimes and verify 100% pass before committing or releasing:

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File .\tests\bridge.Tests.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\bridge.Tests.ps1
```

### Runtime & Coding Constraints
- **PowerShell 5.1 compatibility is mandatory**: do not use PowerShell 7-only syntax (no ternary `?:`, null-coalescing `??`, pipeline chain `&&` / `||`, or `Join-Path` with more than two positional path arguments).
- Write JSON files as UTF-8 without BOM via `Write-Utf8NoBom`.
- Keep tests isolated with `-StateFile` inside `tests/temp_test_sandbox` so runs never touch the real `~/.gemini/config/` state.
- Preserve LF line endings across repository files.

## 4. Hook, Installer & Release Invariants

- **Hook stdout/stderr contract**: In `-HookMode`, `stdout` must emit only valid JSON (`{}`); all logs must go to `stderr` via `Write-Log`. `-HookMode` reads optional `workspacePaths` JSON from redirected `stdin`, forces `-Action Bridge`, and must stay well within the 15-second `hooks.json` timeout.
- **Non-Windows guard**: On non-Windows platforms, `bridge.ps1` must exit `0` without modifying files (printing `{}` in `-HookMode`).
- **Installer packaging**: `install.ps1` copies sibling repository files relative to `$PSScriptRoot`; never document `irm .../install.ps1 | iex` as a standalone installer unless `install.ps1` itself is redesigned to fetch remote artifacts.
- **Uninstaller safety**: `scripts/uninstall.ps1` must restore bridges before removing the plugin directory (unless `-KeepBridges`) and relocate CWD out of the installed plugin directory before deletion.
- **Version synchronization**: When bumping a release version, keep `plugin.json`, `scripts/bridge.ps1` (synopsis and state schema version), `tests/bridge.Tests.ps1`, `README.md`, `README.zh-CN.md`, and `CHANGELOG.md` in sync.
