# antigravity-junction-skill-fix (Antigravity Windows 目录链接修复插件与工具集)

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Platform](https://img.shields.io/badge/Platform-Windows-0078D6.svg?logo=windows)](https://www.microsoft.com/windows)
[![Antigravity Plugin](https://img.shields.io/badge/Antigravity-Plugin-brightgreen.svg)](https://antigravity.google)
[![Awesome Antigravity Tools](https://img.shields.io/badge/Awesome-Antigravity--Tools-brightgreen?logo=google&logoColor=white)](https://github.com/wllzhang/awesome-antigravity-tools)
[![PowerShell](https://img.shields.io/badge/PowerShell-5.1%20%7C%207%2B-5391FE.svg?logo=powershell)](https://github.com/PowerShell/PowerShell)

**antigravity-junction-skill-fix** 是一套开源的 Antigravity 插件与独立命令行工具，专为解决 Antigravity 在 Windows 下**无法识别通过目录联接（NTFS Junction `mklink /J`）或目录符号链接（Symlink `mklink /D`）挂载的 Skills** 而设计。

[English Documentation (英文文档)](README.md) · [更新日志 (Changelog)](CHANGELOG.md)

---

## 🔍 问题根因解析

Antigravity 的核心文件发现与调度引擎是基于 Go 1.23+ 编译的本地 Language Server（`language_server.exe`）：
1. 在未开启 Windows 开发者模式的普通权限下，Skills Manager、Magpie 等管理工具会自动回退为创建 **NTFS 目录联接（`mklink /J`）**。
2. 自 Go 1.23 起（默认 `GODEBUG=winsymlink=1`），Go 标准库将 Windows NTFS Junction 归类为 **`fs.ModeIrregular`**（既非 `IsDir()` 也非 `fs.ModeSymlink`），导致 Antigravity 技能扫描器直接静默跳过所有 Junction 技能。
3. 同时，自 Antigravity `1.5.2+` 起，工作区内的 `.agents/skills.json` 受安全策略限制，禁止引用仓库根目录之外的外部路径。

---

## 💡 v2.1 混合双引擎解决方案

`v2.1.0` 在**混合双模式引擎（`-Mode Auto`）**基础上引入了**零污染外置状态存储**，保证工作区桥接技能目录与源目录字节级完全一致：

```mermaid
flowchart LR
    A["SessionStart 钩子"] --> B{"全局目录还是工作区?"}
    B -->|"全局 (~/.gemini/config/skills)"| C["Manifest 模式: 生成 skills.json"]
    B -->|"工作区 (.agents/skills)"| D["HardLink 模式: 实体目录 + 外置状态"]
    C --> E["成功识别 SKILL.md (零差异 / 零冲突)"]
    D --> E
```

### 1. 全局技能目录（`~/.gemini/config/skills/`）→ 无损 `Manifest` 模式
- **彻底告别 `TARGET_CONFLICT`**：保留磁盘上的目录联接 / 符号链接原封不动，与 `skills-manager-cli` 等包管理器 100% 兼容，随时增删更新零冲突。
- **Agent 直改源头本体**：自动维护 `~/.gemini/config/skills.json`（`entries` + `include_only`）直接指向真实源目录，Agent 读取和修改的直接就是唯一本体，永不分叉。
- **跨盘符零拷贝**：即使源目录位于 `D:` 盘而全局配置位于 `C:` 盘，也无需复制任何文件。
- **v1 自动迁移**：首次运行会自动将全局目录下遗留的 v1 `.bridge_meta.json` 桥接目录无损还原回原生目录链接。

### 2. 工作区技能目录（`.agents/skills/`、`.gemini/skills/`）→ 零污染 `HardLink` 模式
- **技能目录零污染**：桥接元数据统一写入全局外置隐藏文件 `~/.gemini/config/.junction_bridge_state.json`，不再向技能目录内写入 `.bridge_meta.json`。彻底消除 Skills Manager 中的「项目较新」误报与上游更新拦截（`held_back_removals`）。
- **旧版元数据自动迁移**：下次执行时自动将历史遗留的目录内 `.bridge_meta.json` 迁移至外置状态文件并清理原文件。
- **无变更真幂等**：无文件改动时不重写状态文件；跨盘 `Copy` 兜底模式精确保持源文件 `LastWriteTimeUtc` 时间戳。
- **绕过工作区外部路径限制**：将外部目录链接透明重构为实体文件夹（`d----`）+ 零空间冗余的 NTFS 文件硬链接。
- **断链自愈**：通过 Win32 文件 ID 检测编辑器原子保存（`tmp -> rename`）导致的硬链接断裂，自动保留最新修改并重新打通硬链接。
- **新建文件反向同步**：在桥接目录内新建的文件会自动反向同步至源目录并建立硬链接（始终排除 `.git` 与 `.bridge_meta.json`），不再被清理逻辑误删。
- **无特权安全还原**：即使元数据记录原类型为 `SymbolicLink`，在未开启开发者模式时 `-Action Restore` 也会自动回退为 `mklink /J`，杜绝还原失败。

---

## 🚀 快速上手

### 方式 1：作为 Antigravity 插件一键安装（推荐）

**PowerShell 一行安装**（兼容 PowerShell 7+ 与 Windows PowerShell 5.1：浅克隆到 `$env:TEMP`，携带仓库内插件文件执行 `install.ps1`，完成后自动清理临时目录）：

```powershell
$d = Join-Path $env:TEMP "antigravity-junction-skill-fix-$(Get-Random)"; try { git clone --depth 1 https://github.com/wllzhang/antigravity-junction-skill-fix.git $d; if ($LASTEXITCODE -eq 0) { $ps = if (Get-Command pwsh -ErrorAction SilentlyContinue) { 'pwsh' } else { 'powershell' }; & $ps -NoProfile -ExecutionPolicy Bypass -File (Join-Path $d 'install.ps1') } } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
```

**或本地克隆后安装**（如需仅安装到当前工作区，可追加 `-Workspace`）：

```powershell
git clone https://github.com/wllzhang/antigravity-junction-skill-fix.git
cd antigravity-junction-skill-fix
pwsh -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
```
*(如果是 Windows PowerShell 5.1 环境，可运行 `powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1`)*

安装程序会将插件部署到 `~/.gemini/config/plugins/antigravity-junction-skill-fix` 并立即执行一次初始化扫描。此后每次开启新会话（`SessionStart`），插件都会自动维护全局清单与工作区硬链接桥接。

---

### 方式 2：纯命令行独立运行

```powershell
# 1. 扫描当前技能链接、Manifest 映射与硬链接桥接状态
pwsh .\scripts\bridge.ps1 -Action Scan

# 2. 执行自动模式处理 (全局走 Manifest，工作区/自定义目录走 HardLink)
pwsh .\scripts\bridge.ps1 -Action Bridge

# 3. 显式指定运行模式 (-Mode Auto | Manifest | HardLink)
pwsh .\scripts\bridge.ps1 -Action Bridge -TargetDir "D:\my-skills" -Mode Manifest

# 4. 增量同步与硬链接自愈
pwsh .\scripts\bridge.ps1 -Action Sync

# 5. 一键无损还原 (恢复目录链接 / 清理托管的 Manifest 条目)
pwsh .\scripts\bridge.ps1 -Action Restore

# 6. 查看当前状态清单
pwsh .\scripts\bridge.ps1 -Action Status
```

---

## 🛠️ 彻底卸载

如需卸载，运行卸载脚本即可无损还原所有状态并清理插件文件：

```powershell
# 直接从已安装插件目录执行（一行安装后无需重新克隆）
pwsh -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\.gemini\config\plugins\antigravity-junction-skill-fix\scripts\uninstall.ps1"

# 或在本地克隆仓库中执行
pwsh -NoProfile -ExecutionPolicy Bypass -File .\scripts\uninstall.ps1
```
*(Windows PowerShell 5.1 环境将 `pwsh` 替换为 `powershell`。)*

---

## 🧪 自动化测试

项目内置端到端测试套件，覆盖多层嵌套链接解析、硬链接实时同步、断链自愈、新建文件反向同步、无特权还原回退、外置状态迁移与无变更幂等以及 Manifest 模式（`skills.json` 合并与 v1 自动迁移）：

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File .\tests\bridge.Tests.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\bridge.Tests.ps1
```

测试在 GitHub Actions（`windows-latest` 虚拟机）上对 `pwsh` 与 Windows PowerShell 5.1（`powershell`）进行持续集成验证。

---

## 📄 开源许可证

本项目基于 [MIT License](LICENSE) 开源发布。
