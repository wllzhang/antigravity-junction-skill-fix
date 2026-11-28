<#
.SYNOPSIS
    antigravity-junction-skill-fix - Hybrid Skill Discovery Bridge (v2.1.0)
    Resolves Antigravity skill discovery failures on Windows for NTFS Junctions and Symlinks.

.DESCRIPTION
    Operates in two modes:
    - Manifest Mode (default for global ~/.gemini/config/skills):
      Preserves NTFS Junctions and Directory Symlinks untouched on disk (100% compatible with
      Skills Manager / symlink managers) and generates/maintains ~/.gemini/config/skills.json
      pointing to canonical upstream skill directories. Automatically migrates legacy v1 bridges.
    - HardLink Mode (default for workspace .agents/skills and .gemini/skills):
      Converts reparse points into real directories containing zero-copy NTFS hardlinks,
      stores bridge metadata in an external hidden state file (~/.gemini/config/.junction_bridge_state.json)
      to avoid polluting skill folders, provides severed-hardlink self-healing, reverse-sync
      for newly created files, no-op sync idempotency, and unprivileged SymbolicLink -> Junction restore fallback.

.PARAMETER Action
    Operation to perform: 'Scan', 'Bridge', 'Sync', 'Restore', or 'Status'. Default is 'Bridge'.

.PARAMETER TargetDir
    Explicit directory or directories to inspect. Defaults to global and workspace skills directories.

.PARAMETER Mode
    Engine mode: 'Auto' (Manifest for global, HardLink for workspace/custom), 'Manifest', or 'HardLink'.

.PARAMETER Force
    Force re-bridging even if up-to-date (HardLink mode) or force manifest rewrite.

.PARAMETER StateFile
    Optional custom path for the external HardLink bridge state store JSON file.
    Defaults to $env:ANTIGRAVITY_BRIDGE_STATE_FILE or ~/.gemini/config/.junction_bridge_state.json.

.PARAMETER HookMode
    Runs in Antigravity lifecycle hook mode (reads stdin context, outputs JSON {} to stdout).
#>

[CmdletBinding(DefaultParameterSetName = 'Cli')]
param(
    [Parameter(ParameterSetName = 'Cli', Position = 0)]
    [ValidateSet('Scan', 'Bridge', 'Sync', 'Restore', 'Status')]
    [string]$Action = 'Bridge',

    [Parameter(ParameterSetName = 'Cli')]
    [string[]]$TargetDir,

    [Parameter(ParameterSetName = 'Cli')]
    [ValidateSet('Auto', 'Manifest', 'HardLink')]
    [string]$Mode = 'Auto',

    [Parameter(ParameterSetName = 'Cli')]
    [switch]$Force,

    [string]$StateFile,

    [Parameter(ParameterSetName = 'Hook')]
    [switch]$HookMode
)

# ------------------------------------------------------------------------------
# 1. Cross-Platform Guard
# ------------------------------------------------------------------------------
$isWindowsOS = if ($PSVersionTable.Platform) {
    $PSVersionTable.Platform -eq 'Win32NT'
} else {
    [System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT
}

if (-not $isWindowsOS) {
    if ($HookMode) {
        Write-Output '{}'
    } else {
        Write-Host "antigravity-junction-skill-fix: Running on non-Windows OS ($([System.Environment]::OSVersion.Platform)). Symlinks are natively supported. No bridge required." -ForegroundColor Cyan
    }
    exit 0
}

# ------------------------------------------------------------------------------
# 2. Win32 NTFS File Identity Helper
# ------------------------------------------------------------------------------
if (-not ('BridgeNtfsUtil' -as [type])) {
    try {
        Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;

public static class BridgeNtfsUtil {
    [StructLayout(LayoutKind.Sequential)]
    private struct BY_HANDLE_FILE_INFORMATION {
        public uint FileAttributes;
        public uint CreationTimeLow;
        public uint CreationTimeHigh;
        public uint LastAccessTimeLow;
        public uint LastAccessTimeHigh;
        public uint LastWriteTimeLow;
        public uint LastWriteTimeHigh;
        public uint VolumeSerialNumber;
        public uint FileSizeHigh;
        public uint FileSizeLow;
        public uint NumberOfLinks;
        public uint FileIndexHigh;
        public uint FileIndexLow;
    }

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern IntPtr CreateFileW(
        string lpFileName,
        uint dwDesiredAccess,
        uint dwShareMode,
        IntPtr lpSecurityAttributes,
        uint dwCreationDisposition,
        uint dwFlagsAndAttributes,
        IntPtr hTemplateFile);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetFileInformationByHandle(
        IntPtr hFile,
        out BY_HANDLE_FILE_INFORMATION lpFileInformation);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);

    private static bool TryGetFileId(string path, out uint vol, out uint idxHigh, out uint idxLow) {
        vol = 0; idxHigh = 0; idxLow = 0;
        IntPtr invalid = new IntPtr(-1);
        IntPtr handle = CreateFileW(path, 0, 7, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero);
        if (handle == invalid || handle == IntPtr.Zero) {
            return false;
        }
        try {
            BY_HANDLE_FILE_INFORMATION info;
            if (!GetFileInformationByHandle(handle, out info)) {
                return false;
            }
            vol = info.VolumeSerialNumber;
            idxHigh = info.FileIndexHigh;
            idxLow = info.FileIndexLow;
            return true;
        } finally {
            CloseHandle(handle);
        }
    }

    public static bool AreSamePhysicalFile(string pathA, string pathB) {
        uint vA, hA, lA, vB, hB, lB;
        if (!TryGetFileId(pathA, out vA, out hA, out lA)) return false;
        if (!TryGetFileId(pathB, out vB, out hB, out lB)) return false;
        return (vA == vB) && (hA == hB) && (lA == lB);
    }
}
"@ -ErrorAction Stop
    } catch {
        # Fallback handled in Test-SamePhysicalFile
    }
}

# ------------------------------------------------------------------------------
# 3. Helper Functions
# ------------------------------------------------------------------------------

function Write-Log {
    param([string]$Message, [string]$Level = 'Info')
    if ($HookMode) {
        [System.Console]::Error.WriteLine("[bridge-fix][$Level] $Message")
    } else {
        $color = switch ($Level) {
            'Warn'    { 'Yellow' }
            'Error'   { 'Red' }
            'Success' { 'Green' }
            default   { 'Cyan' }
        }
        Write-Host "[bridge-fix][$Level] $Message" -ForegroundColor $color
    }
}

function Normalize-PathString {
    param([string]$Path)
    if (-not $Path) { return '' }
    try {
        $full = [System.IO.Path]::GetFullPath($Path)
        if ($full -match '^[A-Za-z]:\\$') { return $full }
        return $full.TrimEnd('\', '/')
    } catch {
        return $Path.TrimEnd('\', '/')
    }
}

function Normalize-ManifestPath {
    param([string]$Path)
    if (-not $Path) { return '' }
    $norm = ($Path -replace '\\', '/')
    if ($norm -match '^[A-Za-z]:/$' -or $norm -eq '/') { return $norm }
    if ($norm -match '^[A-Za-z]:$') { return "$norm/" }
    return $norm.TrimEnd('/')
}

function Join-ManifestTargetPath {
    param([string]$Parent, [string]$Leaf)
    $normParent = Normalize-ManifestPath -Path $Parent
    return "$($normParent.TrimEnd('/'))/$Leaf"
}

function Test-IsTransientTempFile {
    param([string]$FileName)
    return ($FileName -like '.ego-runner-*')
}

function Test-IsExcludedRelativePath {
    param([string]$RelPath)
    if (-not $RelPath) { return $false }
    return (
        $RelPath -ieq '.git' -or
        $RelPath -imatch '^\.git[\\/]' -or
        $RelPath -imatch '[\\/]\.git([\\/]|$)' -or
        $RelPath -ieq '.bridge_meta.json' -or
        $RelPath -imatch '[\\/]\.bridge_meta\.json$'
    )
}

function Test-SamePhysicalFile {
    param([string]$PathA, [string]$PathB)
    if (('BridgeNtfsUtil' -as [type])) {
        return [BridgeNtfsUtil]::AreSamePhysicalFile($PathA, $PathB)
    }
    try {
        $normB = Normalize-PathString -Path $PathB
        $list = cmd /c "fsutil hardlink list `"$PathA`" 2>nul"
        foreach ($line in $list) {
            if ($line -and ($normB.EndsWith($line.Trim(), [System.StringComparison]::OrdinalIgnoreCase))) {
                return $true
            }
        }
    } catch {}
    return $false
}

function Write-Utf8NoBom {
    param([string]$Path, [string]$Content)
    $parent = Split-Path -Path $Path -Parent
    if ($parent -and (-not (Test-Path -LiteralPath $parent))) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    [System.IO.File]::WriteAllText($Path, $Content, (New-Object System.Text.UTF8Encoding($false)))
}

function Remove-BridgeContentsSafe {
    param(
        [string]$BridgeDir,
        [string]$UpstreamRoot,
        [switch]$RemoveRoot
    )

    if (-not (Test-Path -LiteralPath $BridgeDir)) { return }

    $roRels = [System.Collections.Generic.List[string]]::new()
    $allFiles = Get-ChildItem -LiteralPath $BridgeDir -Recurse -File -Force -ErrorAction SilentlyContinue
    foreach ($f in $allFiles) {
        if (($f.Attributes -band [System.IO.FileAttributes]::ReadOnly) -ne 0) {
            if ($f.Name -ne '.bridge_meta.json') {
                $rel = $f.FullName.Substring($BridgeDir.Length).TrimStart('\', '/')
                $roRels.Add($rel) | Out-Null
            }
            try {
                $f.Attributes = ($f.Attributes -band (-bnot [System.IO.FileAttributes]::ReadOnly))
            } catch {}
        }
    }

    if ($RemoveRoot) {
        Remove-Item -LiteralPath $BridgeDir -Recurse -Force -ErrorAction Stop
    } else {
        Get-ChildItem -LiteralPath $BridgeDir -Force | Remove-Item -Recurse -Force -ErrorAction Stop
    }

    if ($UpstreamRoot -and (Test-Path -LiteralPath $UpstreamRoot -PathType Container)) {
        foreach ($rel in $roRels) {
            $upFile = Join-Path $UpstreamRoot $rel
            if (Test-Path -LiteralPath $upFile -PathType Leaf) {
                try {
                    $upItem = Get-Item -LiteralPath $upFile -Force
                    $upItem.Attributes = ($upItem.Attributes -bor [System.IO.FileAttributes]::ReadOnly)
                } catch {}
            }
        }
    }
}

function Test-IsReparsePoint {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        return (($item.Attributes.value__ -band 1024) -ne 0)
    } catch {
        return $false
    }
}

function Get-LinkTypeAndRawTarget {
    param([string]$Path)
    $item = Get-Item -LiteralPath $Path -Force
    $linkType = if ($item.LinkType) { $item.LinkType } else { 'Junction' }

    $rawTarget = $null
    if ($item.PSObject.Properties['LinkTarget'] -and $item.LinkTarget) {
        $rawTarget = $item.LinkTarget
    } elseif ($item.PSObject.Properties['Target'] -and $item.Target) {
        $rawTarget = if ($item.Target -is [array]) { $item.Target[0] } else { $item.Target }
    }

    if (-not $rawTarget) {
        $dirOutput = cmd /c "dir /a:l `"$Path`" 2>nul"
        if ($dirOutput -match '\[(.*?)\]') {
            $rawTarget = $Matches[1]
        }
    }

    return @{
        LinkType  = $linkType
        RawTarget = $rawTarget
    }
}

function Resolve-TargetRecursive {
    param([string]$Path)
    $current = $Path
    $visited = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    while ($true) {
        if (-not $current -or (-not (Test-Path -LiteralPath $current))) { break }
        $item = Get-Item -LiteralPath $current -Force

        if (($item.Attributes.value__ -band 1024) -eq 0) {
            return $current
        }

        if ($visited.Contains($current)) {
            Write-Log "Circular junction detected at: $current" 'Warn'
            return $current
        }
        $visited.Add($current) | Out-Null

        $nextTarget = $null
        if ($item.PSObject.Properties['ResolvedTarget'] -and $item.ResolvedTarget) {
            $nextTarget = $item.ResolvedTarget
        } else {
            $linkInfo = Get-LinkTypeAndRawTarget -Path $current
            $nextTarget = $linkInfo.RawTarget
        }

        if (-not $nextTarget -or (-not (Test-Path -LiteralPath $nextTarget))) {
            return $current
        }
        $current = $nextTarget
    }
    return $current
}

$script:BridgeStateCachePath = $null
$script:BridgeStateMap = $null

function Get-BridgeStateFilePath {
    if ($StateFile) {
        return (Normalize-PathString -Path $StateFile)
    }
    if ($env:ANTIGRAVITY_BRIDGE_STATE_FILE) {
        return (Normalize-PathString -Path $env:ANTIGRAVITY_BRIDGE_STATE_FILE)
    }
    $userHome = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
    if (-not $userHome) { return '' }
    return (Normalize-PathString -Path (Join-Path $userHome '.gemini\config\.junction_bridge_state.json'))
}

function Get-BridgeStateMap {
    $statePath = Get-BridgeStateFilePath
    if ($null -ne $script:BridgeStateMap -and $script:BridgeStateCachePath -ieq $statePath) {
        return $script:BridgeStateMap
    }

    $map = [ordered]@{}
    if ($statePath -and (Test-Path -LiteralPath $statePath -PathType Leaf)) {
        try {
            $raw = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8
            if ($raw -and $raw.Trim()) {
                $doc = $raw | ConvertFrom-Json
                if ($doc -and $doc.PSObject.Properties['bridges'] -and $doc.bridges) {
                    foreach ($prop in $doc.bridges.PSObject.Properties) {
                        if ($prop.Name -and $null -ne $prop.Value) {
                            $normKey = Normalize-PathString -Path $prop.Name
                            $map[$normKey] = $prop.Value
                        }
                    }
                }
            }
        } catch {
            Write-Log "Could not parse bridge state store '$statePath'; starting with empty map." 'Warn'
        }
    }

    $script:BridgeStateCachePath = $statePath
    $script:BridgeStateMap = $map
    return $script:BridgeStateMap
}

function Find-BridgeStateKey {
    param($Map, [string]$Path)
    $norm = Normalize-PathString -Path $Path
    if (-not $norm -or -not $Map) { return $null }
    foreach ($k in @($Map.Keys)) {
        if ($k -ieq $norm) { return $k }
    }
    return $null
}

function Write-BridgeStateStore {
    param($Map)
    $statePath = Get-BridgeStateFilePath
    if (-not $statePath) { return }

    if (-not $Map -or $Map.Count -eq 0) {
        if (Test-Path -LiteralPath $statePath -PathType Leaf) {
            try { (Get-Item -LiteralPath $statePath -Force).Attributes = 'Archive' } catch {}
            Remove-Item -LiteralPath $statePath -Force -ErrorAction SilentlyContinue
        }
        return
    }

    $sortedBridges = [ordered]@{}
    foreach ($k in @($Map.Keys | Sort-Object)) {
        $sortedBridges[$k] = $Map[$k]
    }
    $payload = [ordered]@{
        version   = '2.1.0'
        updatedAt = (Get-Date).ToString('o')
        bridges   = $sortedBridges
    }

    if (Test-Path -LiteralPath $statePath -PathType Leaf) {
        try { (Get-Item -LiteralPath $statePath -Force).Attributes = 'Archive' } catch {}
    }
    Write-Utf8NoBom -Path $statePath -Content (($payload | ConvertTo-Json -Depth 6) + "`r`n")
    try { (Get-Item -LiteralPath $statePath -Force).Attributes = 'Hidden, Archive' } catch {}
}

function Test-HasLegacyBridgeMeta {
    param([string]$Path)
    $metaFile = Join-Path $Path '.bridge_meta.json'
    return (Test-Path -LiteralPath $metaFile -PathType Leaf)
}

function Remove-LegacyBridgeMetaFile {
    param([string]$Path)
    $metaFile = Join-Path $Path '.bridge_meta.json'
    if (Test-Path -LiteralPath $metaFile -PathType Leaf) {
        try { (Get-Item -LiteralPath $metaFile -Force).Attributes = 'Archive' } catch {}
        Remove-Item -LiteralPath $metaFile -Force -ErrorAction SilentlyContinue
    }
}

function Test-IsBridgedFolder {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return $false }
    if (Test-IsReparsePoint -Path $Path) { return $false }
    if (Test-HasLegacyBridgeMeta -Path $Path) { return $true }
    $map = Get-BridgeStateMap
    return ($null -ne (Find-BridgeStateKey -Map $map -Path $Path))
}

function Read-BridgeMeta {
    param([string]$Path)
    $map = Get-BridgeStateMap
    $key = Find-BridgeStateKey -Map $map -Path $Path
    if ($null -ne $key) {
        return $map[$key]
    }
    $metaFile = Join-Path $Path '.bridge_meta.json'
    if (Test-Path -LiteralPath $metaFile -PathType Leaf) {
        try {
            return (Get-Content -LiteralPath $metaFile -Raw -Encoding UTF8 | ConvertFrom-Json)
        } catch {
            return $null
        }
    }
    return $null
}

function Save-BridgeMeta {
    param([string]$Path, [psobject]$Meta)
    $normPath = Normalize-PathString -Path $Path
    $map = Get-BridgeStateMap
    $existingKey = Find-BridgeStateKey -Map $map -Path $normPath
    if ($null -ne $existingKey -and $existingKey -cne $normPath) {
        $map.Remove($existingKey)
    }
    $map[$normPath] = $Meta
    Write-BridgeStateStore -Map $map
    Remove-LegacyBridgeMetaFile -Path $Path
}

function Remove-BridgeMeta {
    param([string]$Path)
    $map = Get-BridgeStateMap
    $existingKey = Find-BridgeStateKey -Map $map -Path $Path
    if ($null -ne $existingKey) {
        $map.Remove($existingKey)
        Write-BridgeStateStore -Map $map
    }
    Remove-LegacyBridgeMetaFile -Path $Path
}

function Prune-StaleBridgeStateForParent {
    param([string]$ParentDir)
    $normParent = Normalize-PathString -Path $ParentDir
    if (-not $normParent) { return }
    $map = Get-BridgeStateMap
    if (-not $map -or $map.Count -eq 0) { return }

    $toRemove = [System.Collections.Generic.List[string]]::new()
    foreach ($k in @($map.Keys)) {
        $kParent = Normalize-PathString -Path (Split-Path -Path $k -Parent)
        if ($kParent -ieq $normParent) {
            if (-not (Test-Path -LiteralPath $k -PathType Container) -or (Test-IsReparsePoint -Path $k)) {
                $toRemove.Add($k) | Out-Null
            }
        }
    }
    if ($toRemove.Count -gt 0) {
        foreach ($rk in $toRemove) {
            $map.Remove($rk)
            Write-Log "Pruned stale bridge state entry: $rk" 'Info'
        }
        Write-BridgeStateStore -Map $map
    }
}

function Copy-FilePreservingTimestamp {
    param([string]$SourceFile, [string]$DestFile)
    Copy-Item -LiteralPath $SourceFile -Destination $DestFile -Force
    try {
        $srcItem = Get-Item -LiteralPath $SourceFile -Force
        $dstItem = Get-Item -LiteralPath $DestFile -Force
        if ($dstItem.LastWriteTimeUtc -ne $srcItem.LastWriteTimeUtc) {
            $wasReadOnly = (($dstItem.Attributes -band [System.IO.FileAttributes]::ReadOnly) -ne 0)
            if ($wasReadOnly) {
                $dstItem.Attributes = ($dstItem.Attributes -band (-bnot [System.IO.FileAttributes]::ReadOnly))
            }
            $dstItem.LastWriteTimeUtc = $srcItem.LastWriteTimeUtc
            if ($wasReadOnly) {
                $dstItem.Attributes = ($dstItem.Attributes -bor [System.IO.FileAttributes]::ReadOnly)
            }
        }
    } catch {}
}

function Create-HardLinkOrCopy {
    param([string]$SourceFile, [string]$DestFile)

    $destDir = [System.IO.Path]::GetDirectoryName($DestFile)
    if (-not (Test-Path -LiteralPath $destDir)) {
        New-Item -ItemType Directory -Path $destDir -Force | Out-Null
    }

    if (Test-Path -LiteralPath $DestFile) {
        try {
            $existing = Get-Item -LiteralPath $DestFile -Force
            if (($existing.Attributes -band [System.IO.FileAttributes]::ReadOnly) -ne 0) {
                $existing.Attributes = ($existing.Attributes -band (-bnot [System.IO.FileAttributes]::ReadOnly))
            }
        } catch {}
        Remove-Item -LiteralPath $DestFile -Force
    }

    $srcRoot = [System.IO.Path]::GetPathRoot($SourceFile)
    $destRoot = [System.IO.Path]::GetPathRoot($DestFile)

    if ($srcRoot -and $destRoot -and ($srcRoot.TrimEnd('\') -ieq $destRoot.TrimEnd('\'))) {
        try {
            New-Item -ItemType HardLink -Path $DestFile -Target $SourceFile -Force -ErrorAction Stop | Out-Null
            return 'HardLink'
        } catch {
            Copy-FilePreservingTimestamp -SourceFile $SourceFile -DestFile $DestFile
            return 'Copy'
        }
    } else {
        Copy-FilePreservingTimestamp -SourceFile $SourceFile -DestFile $DestFile
        return 'Copy'
    }
}

# ------------------------------------------------------------------------------
# 4. HardLink Mode Operations (Workspace / Custom Directories)
# ------------------------------------------------------------------------------

function Invoke-BridgeDirectory {
    param(
        [string]$DirectoryPath,
        [switch]$ForceBridge
    )

    if (-not (Test-Path -LiteralPath $DirectoryPath)) { return }

    $isReparse = Test-IsReparsePoint -Path $DirectoryPath
    $isBridged = Test-IsBridgedFolder -Path $DirectoryPath

    if (-not $isReparse -and -not $isBridged) {
        return
    }

    if ($isBridged -and -not $ForceBridge) {
        Invoke-SyncDirectory -DirectoryPath $DirectoryPath
        return
    }

    if ($isBridged -and $ForceBridge) {
        $existingMeta = Read-BridgeMeta -Path $DirectoryPath
        if (-not $existingMeta) { return }
        $rawTarget = $existingMeta.linkTarget
        $linkType = $existingMeta.originalType
        $targetToCheck = if ($rawTarget) { $rawTarget } else { $existingMeta.resolvedTarget }
        $resolvedTarget = Resolve-TargetRecursive -Path $targetToCheck

        if (-not $resolvedTarget -or (-not (Test-Path -LiteralPath $resolvedTarget))) {
            Write-Log "Cannot force re-bridge '$DirectoryPath': Target '$resolvedTarget' does not exist." 'Warn'
            return
        }

        Write-Log "Force re-bridging: $DirectoryPath -> $resolvedTarget (Type: $linkType)" 'Info'
        Remove-BridgeContentsSafe -BridgeDir $DirectoryPath -UpstreamRoot $resolvedTarget
    } else {
        $linkInfo = Get-LinkTypeAndRawTarget -Path $DirectoryPath
        $rawTarget = $linkInfo.RawTarget
        $linkType = $linkInfo.LinkType
        $resolvedTarget = Resolve-TargetRecursive -Path $DirectoryPath

        if (-not $resolvedTarget -or (-not (Test-Path -LiteralPath $resolvedTarget))) {
            Write-Log "Cannot bridge '$DirectoryPath': Target '$resolvedTarget' does not exist." 'Warn'
            return
        }

        Write-Log "Bridging: $DirectoryPath -> $resolvedTarget (Type: $linkType)" 'Info'

        cmd /c "rmdir `"$DirectoryPath`" >nul 2>nul"

        if (Test-Path -LiteralPath $DirectoryPath) {
            Write-Log "Failed to unmount junction at $DirectoryPath" 'Error'
            return
        }

        New-Item -ItemType Directory -Path $DirectoryPath -Force | Out-Null
    }

    $modeUsed = 'HardLink'
    $syncedList = [System.Collections.Generic.List[string]]::new()
    $srcFiles = Get-ChildItem -LiteralPath $resolvedTarget -Recurse -File -Force
    foreach ($file in $srcFiles) {
        $relativePath = $file.FullName.Substring($resolvedTarget.Length).TrimStart('\', '/')
        if (Test-IsExcludedRelativePath -RelPath $relativePath) { continue }
        $destFile = Join-Path $DirectoryPath $relativePath
        $res = Create-HardLinkOrCopy -SourceFile $file.FullName -DestFile $destFile
        if ($res -eq 'Copy') { $modeUsed = 'Copy' }
        $syncedList.Add($relativePath) | Out-Null
    }

    $meta = [PSCustomObject][ordered]@{
        version        = '2.1.0'
        originalType   = $linkType
        linkTarget     = $rawTarget
        resolvedTarget = $resolvedTarget
        bridgedAt      = (Get-Date).ToString('o')
        lastSyncAt     = (Get-Date).ToString('o')
        bridgeMode     = $modeUsed
        syncedFiles    = @($syncedList | Sort-Object)
    }

    Save-BridgeMeta -Path $DirectoryPath -Meta $meta
    Write-Log "Bridge created successfully: $DirectoryPath ($modeUsed mode)" 'Success'
}

function Invoke-SyncDirectory {
    param([string]$DirectoryPath)

    $meta = Read-BridgeMeta -Path $DirectoryPath
    if (-not $meta) { return }

    $hadLegacyMeta = Test-HasLegacyBridgeMeta -Path $DirectoryPath
    $inExternalStore = ($null -ne (Find-BridgeStateKey -Map (Get-BridgeStateMap) -Path $DirectoryPath))

    $targetToCheck = if ($meta.linkTarget) { $meta.linkTarget } else { $meta.resolvedTarget }
    $currentResolved = Resolve-TargetRecursive -Path $targetToCheck

    if (-not $currentResolved -or (-not (Test-Path -LiteralPath $currentResolved))) {
        Write-Log "Cannot sync '$DirectoryPath': Source target '$currentResolved' no longer exists." 'Warn'
        return
    }

    $targetChanged = ($currentResolved -ine $meta.resolvedTarget)
    if ($targetChanged) {
        Write-Log "Upstream target updated: '$($meta.resolvedTarget)' -> '$currentResolved'" 'Info'
    }

    $srcFiles = Get-ChildItem -LiteralPath $currentResolved -Recurse -File -Force
    $destFiles = Get-ChildItem -LiteralPath $DirectoryPath -Recurse -File -Force | Where-Object { $_.Name -ne '.bridge_meta.json' }

    $srcRelMap = @{}
    foreach ($f in $srcFiles) {
        $rel = $f.FullName.Substring($currentResolved.Length).TrimStart('\', '/')
        if (Test-IsExcludedRelativePath -RelPath $rel) { continue }
        $srcRelMap[$rel] = $f
    }

    $destRelMap = @{}
    foreach ($df in $destFiles) {
        $rel = $df.FullName.Substring($DirectoryPath.Length).TrimStart('\', '/')
        if (Test-IsExcludedRelativePath -RelPath $rel) { continue }
        $destRelMap[$rel] = $df
    }

    $hasSyncedManifest = ($null -ne $meta.PSObject.Properties['syncedFiles'])
    $prevSyncedSet = $null
    if ($hasSyncedManifest) {
        $prevSyncedSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($sf in @($meta.syncedFiles)) {
            if ($sf) { $prevSyncedSet.Add([string]$sf) | Out-Null }
        }
    }

    $hasUpdated = $targetChanged
    $modeUsed = if ($meta.bridgeMode) { $meta.bridgeMode } else { 'HardLink' }

    # 1. Handle files present in bridge but absent in upstream
    foreach ($rel in @($destRelMap.Keys)) {
        if (-not $srcRelMap.ContainsKey($rel)) {
            $destItem = $destRelMap[$rel]
            if (Test-IsTransientTempFile -FileName $destItem.Name) {
                continue
            }

            if ($hasSyncedManifest -and (-not $prevSyncedSet.Contains($rel))) {
                $upstreamDest = Join-Path $currentResolved $rel
                $res = Create-HardLinkOrCopy -SourceFile $destItem.FullName -DestFile $upstreamDest
                if ($res -eq 'Copy') { $modeUsed = 'Copy' }
                $srcRelMap[$rel] = Get-Item -LiteralPath $upstreamDest -Force
                $hasUpdated = $true
                Write-Log "Reverse-synced new file to upstream: $rel" 'Info'
            } else {
                if (($destItem.Attributes -band [System.IO.FileAttributes]::ReadOnly) -ne 0) {
                    try { $destItem.Attributes = ($destItem.Attributes -band (-bnot [System.IO.FileAttributes]::ReadOnly)) } catch {}
                }
                Remove-Item -LiteralPath $destItem.FullName -Force -ErrorAction SilentlyContinue
                $hasUpdated = $true
            }
        }
    }

    # Prune orphaned empty subdirectories
    $destDirs = @(Get-ChildItem -LiteralPath $DirectoryPath -Recurse -Directory -Force -ErrorAction SilentlyContinue |
        Sort-Object { $_.FullName.Length } -Descending)
    foreach ($dd in $destDirs) {
        $relDir = $dd.FullName.Substring($DirectoryPath.Length).TrimStart('\', '/')
        if (Test-IsExcludedRelativePath -RelPath $relDir) { continue }
        $srcDir = Join-Path $currentResolved $relDir
        if (-not (Test-Path -LiteralPath $srcDir)) {
            $remaining = @(Get-ChildItem -LiteralPath $dd.FullName -Force -ErrorAction SilentlyContinue)
            if ($remaining.Count -eq 0) {
                Remove-Item -LiteralPath $dd.FullName -Force -ErrorAction SilentlyContinue
                $hasUpdated = $true
            }
        }
    }

    # 2. Add new upstream files, update Copy mode, or heal severed hardlinks
    foreach ($rel in @($srcRelMap.Keys)) {
        $srcFile = $srcRelMap[$rel]
        $destFile = Join-Path $DirectoryPath $rel

        if (-not $destRelMap.ContainsKey($rel)) {
            $res = Create-HardLinkOrCopy -SourceFile $srcFile.FullName -DestFile $destFile
            if ($res -eq 'Copy') { $modeUsed = 'Copy' }
            $hasUpdated = $true
        } elseif ($modeUsed -eq 'Copy' -or $targetChanged) {
            $destFileItem = $destRelMap[$rel]
            if ($srcFile.Length -ne $destFileItem.Length -or $srcFile.LastWriteTimeUtc -ne $destFileItem.LastWriteTimeUtc) {
                $res = Create-HardLinkOrCopy -SourceFile $srcFile.FullName -DestFile $destFile
                if ($res -eq 'Copy') { $modeUsed = 'Copy' }
                $hasUpdated = $true
            }
        } elseif ($modeUsed -eq 'HardLink') {
            $destFileItem = $destRelMap[$rel]
            if (-not (Test-SamePhysicalFile -PathA $srcFile.FullName -PathB $destFile)) {
                if ($destFileItem.LastWriteTimeUtc -gt $srcFile.LastWriteTimeUtc) {
                    $res = Create-HardLinkOrCopy -SourceFile $destFile -DestFile $srcFile.FullName
                    Write-Log "Healed severed hardlink (kept newer bridge edit): $rel" 'Info'
                } else {
                    $res = Create-HardLinkOrCopy -SourceFile $srcFile.FullName -DestFile $destFile
                    Write-Log "Healed severed hardlink (kept upstream): $rel" 'Info'
                }
                if ($res -eq 'Copy') { $modeUsed = 'Copy' }
                $hasUpdated = $true
            }
        }
    }

    $newSyncedFiles = @($srcRelMap.Keys | Sort-Object)
    $syncedListChanged = $false
    if ($null -eq $prevSyncedSet -or $prevSyncedSet.Count -ne $newSyncedFiles.Count) {
        $syncedListChanged = $true
    } else {
        foreach ($nf in $newSyncedFiles) {
            if (-not $prevSyncedSet.Contains([string]$nf)) {
                $syncedListChanged = $true
                break
            }
        }
    }

    $metaVersion = if ($meta.PSObject.Properties['version']) { $meta.version } else { '' }
    $metaMode = if ($meta.PSObject.Properties['bridgeMode']) { $meta.bridgeMode } else { '' }
    $metaNeedsSave = $hasUpdated -or $hadLegacyMeta -or (-not $inExternalStore) -or ($metaVersion -ne '2.1.0') -or ($metaMode -ne $modeUsed) -or $syncedListChanged

    if ($metaNeedsSave) {
        $bridgedAtValue = if ($meta.PSObject.Properties['bridgedAt'] -and $meta.bridgedAt) { $meta.bridgedAt } else { (Get-Date).ToString('o') }
        $updatedMeta = [PSCustomObject][ordered]@{
            version        = '2.1.0'
            originalType   = $meta.originalType
            linkTarget     = $meta.linkTarget
            resolvedTarget = $currentResolved
            bridgedAt      = $bridgedAtValue
            lastSyncAt     = (Get-Date).ToString('o')
            bridgeMode     = $modeUsed
            syncedFiles    = $newSyncedFiles
        }

        Save-BridgeMeta -Path $DirectoryPath -Meta $updatedMeta
        if ($hasUpdated) {
            Write-Log "Bridge synced with updates: $DirectoryPath" 'Info'
        } elseif ($hadLegacyMeta) {
            Write-Log "Migrated legacy .bridge_meta.json to external state store: $DirectoryPath" 'Info'
        }
    }
}

function Invoke-RestoreDirectory {
    param([string]$DirectoryPath)

    $meta = Read-BridgeMeta -Path $DirectoryPath
    if (-not $meta) {
        Write-Log "Cannot restore '$DirectoryPath': No bridge metadata found in state store or .bridge_meta.json." 'Warn'
        return
    }

    $originalType = $meta.originalType
    $linkTarget = if ($meta.linkTarget) { $meta.linkTarget } else { $meta.resolvedTarget }
    $resolvedTarget = Resolve-TargetRecursive -Path $linkTarget

    if (-not $resolvedTarget -or (-not (Test-Path -LiteralPath $resolvedTarget -PathType Container))) {
        Write-Log "Cannot restore '$DirectoryPath': Upstream target '$resolvedTarget' does not exist. Keeping directory intact." 'Error'
        return
    }

    $hasSyncedManifest = ($null -ne $meta.PSObject.Properties['syncedFiles'])
    $prevSyncedSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    if ($hasSyncedManifest) {
        foreach ($sf in @($meta.syncedFiles)) {
            if ($sf) { $prevSyncedSet.Add([string]$sf) | Out-Null }
        }
    }

    $localFiles = Get-ChildItem -LiteralPath $DirectoryPath -Recurse -File -Force | Where-Object { $_.Name -ne '.bridge_meta.json' }
    foreach ($lf in $localFiles) {
        if (Test-IsTransientTempFile -FileName $lf.Name) { continue }
        $rel = $lf.FullName.Substring($DirectoryPath.Length).TrimStart('\', '/')
        if (Test-IsExcludedRelativePath -RelPath $rel) { continue }
        $upstreamFile = Join-Path $resolvedTarget $rel
        if (-not (Test-Path -LiteralPath $upstreamFile)) {
            if (-not $hasSyncedManifest -or (-not $prevSyncedSet.Contains($rel))) {
                $upDir = Split-Path -Path $upstreamFile -Parent
                if (-not (Test-Path -LiteralPath $upDir)) {
                    New-Item -ItemType Directory -Path $upDir -Force | Out-Null
                }
                Copy-FilePreservingTimestamp -SourceFile $lf.FullName -DestFile $upstreamFile
                Write-Log "Rescued local file to upstream before restore: $rel" 'Info'
            }
        }
    }

    Write-Log "Restoring '$DirectoryPath' to directory link -> '$linkTarget'..." 'Info'

    Remove-BridgeContentsSafe -BridgeDir $DirectoryPath -UpstreamRoot $resolvedTarget -RemoveRoot

    if ($originalType -ieq 'SymbolicLink') {
        cmd /c "mklink /D `"$DirectoryPath`" `"$linkTarget`" >nul 2>nul"
    }

    if (-not (Test-IsReparsePoint -Path $DirectoryPath)) {
        cmd /c "mklink /J `"$DirectoryPath`" `"$linkTarget`" >nul 2>nul"
    }

    if (Test-IsReparsePoint -Path $DirectoryPath) {
        Remove-BridgeMeta -Path $DirectoryPath
        Write-Log "Restored successfully: $DirectoryPath" 'Success'
    } else {
        Write-Log "Failed to recreate link at: $DirectoryPath" 'Error'
    }
}

# ------------------------------------------------------------------------------
# 5. Manifest Mode Operations (Global ~/.gemini/config/skills -> skills.json)
# ------------------------------------------------------------------------------

function Get-ManifestPathsForSkillsDir {
    param([string]$SkillsDir)
    $configDir = Split-Path -Path (Normalize-PathString -Path $SkillsDir) -Parent
    return @{
        ConfigDir      = $configDir
        SkillsJsonPath = Join-Path $configDir 'skills.json'
        StateJsonPath  = Join-Path $configDir '.junction_bridge_manifest.json'
    }
}

function Read-ManifestState {
    param([string]$StateJsonPath)

    $managedSkills = [ordered]@{}
    $legacyPaths = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    if (-not (Test-Path -LiteralPath $StateJsonPath -PathType Leaf)) {
        return @{
            ManagedSkills = $managedSkills
            LegacyPaths   = $legacyPaths
        }
    }

    try {
        $stateDoc = Get-Content -LiteralPath $StateJsonPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($stateDoc) {
            if ($stateDoc.PSObject.Properties['managedSkills'] -and $stateDoc.managedSkills) {
                foreach ($prop in $stateDoc.managedSkills.PSObject.Properties) {
                    $normP = Normalize-ManifestPath -Path $prop.Name
                    $set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
                    foreach ($leaf in @($prop.Value)) {
                        if ($leaf) { $set.Add([string]$leaf) | Out-Null }
                    }
                    $managedSkills[$normP] = $set
                }
            } elseif ($stateDoc.PSObject.Properties['managedPaths'] -and $stateDoc.managedPaths) {
                foreach ($mp in @($stateDoc.managedPaths)) {
                    if ($mp) {
                        $legacyPaths.Add((Normalize-ManifestPath -Path $mp)) | Out-Null
                    }
                }
            }
        }
    } catch {}

    return @{
        ManagedSkills = $managedSkills
        LegacyPaths   = $legacyPaths
    }
}

function Get-ManifestCoverageInfo {
    param([string]$SkillsDir)

    $exactTargets = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $unrestrictedEntries = [System.Collections.Generic.List[object]]::new()

    $paths = Get-ManifestPathsForSkillsDir -SkillsDir $SkillsDir
    if (-not (Test-Path -LiteralPath $paths.SkillsJsonPath -PathType Leaf)) {
        return @{
            ExactTargets        = $exactTargets
            UnrestrictedEntries = $unrestrictedEntries
        }
    }

    try {
        $raw = Get-Content -LiteralPath $paths.SkillsJsonPath -Raw -Encoding UTF8
        if ($raw -and $raw.Trim()) {
            $doc = $raw | ConvertFrom-Json
            if ($doc -and $doc.PSObject.Properties['entries'] -and $doc.entries) {
                foreach ($entry in @($doc.entries)) {
                    if (-not $entry.path) { continue }
                    $normParent = Normalize-ManifestPath -Path $entry.path
                    $hasIncludeOnly = ($null -ne $entry.PSObject.Properties['include_only'] -and $null -ne $entry.include_only)
                    if ($hasIncludeOnly) {
                        foreach ($itemName in @($entry.include_only)) {
                            if ($itemName) {
                                $exactTargets.Add((Join-ManifestTargetPath -Parent $normParent -Leaf $itemName)) | Out-Null
                            }
                        }
                    } else {
                        $excl = if ($entry.PSObject.Properties['exclude'] -and $entry.exclude) { @($entry.exclude) } else { @() }
                        $unrestrictedEntries.Add(@{ Path = $normParent; Exclude = $excl }) | Out-Null
                    }
                }
            }
        }
    } catch {}

    return @{
        ExactTargets        = $exactTargets
        UnrestrictedEntries = $unrestrictedEntries
    }
}

function Test-IsTargetMappedInManifest {
    param(
        [hashtable]$CoverageInfo,
        [string]$ResolvedTargetPath
    )
    if (-not $ResolvedTargetPath) { return $false }
    $normResolved = Normalize-PathString -Path $ResolvedTargetPath
    $normParent = Normalize-ManifestPath -Path (Split-Path -Path $normResolved -Parent)
    $leaf = Split-Path -Path $normResolved -Leaf
    $joined = Join-ManifestTargetPath -Parent $normParent -Leaf $leaf

    if ($CoverageInfo.ExactTargets.Contains($joined)) {
        return $true
    }

    foreach ($ue in $CoverageInfo.UnrestrictedEntries) {
        if ($ue.Path -ieq $normParent) {
            $excluded = $false
            foreach ($pat in $ue.Exclude) {
                if ($pat -and ($leaf -match "^($pat)$")) {
                    $excluded = $true
                    break
                }
            }
            if (-not $excluded) { return $true }
        }
    }

    return $false
}

function Write-ManifestConfigFiles {
    param(
        [string]$SkillsJsonPath,
        [string]$StateJsonPath,
        [object]$Inherits,
        [System.Collections.Generic.List[object]]$Entries,
        [System.Collections.Specialized.OrderedDictionary]$ManagedSkills,
        [switch]$ForceWrite
    )

    $hasInherits = ($null -ne $Inherits -and @($Inherits).Count -gt 0)
    $hasEntries = ($null -ne $Entries -and $Entries.Count -gt 0)

    if (-not $hasInherits -and -not $hasEntries) {
        if (Test-Path -LiteralPath $SkillsJsonPath -PathType Leaf) {
            Remove-Item -LiteralPath $SkillsJsonPath -Force
        }
        if (Test-Path -LiteralPath $StateJsonPath -PathType Leaf) {
            Remove-Item -LiteralPath $StateJsonPath -Force
        }
        return
    }

    $outputObj = [ordered]@{}
    if ($hasInherits) {
        $outputObj['inherits'] = @($Inherits)
    }
    $outputObj['entries'] = @($Entries)

    $newJson = ($outputObj | ConvertTo-Json -Depth 6) + "`r`n"
    $existingJson = $null
    if (Test-Path -LiteralPath $SkillsJsonPath -PathType Leaf) {
        $existingJson = Get-Content -LiteralPath $SkillsJsonPath -Raw -Encoding UTF8
    }

    if ($ForceWrite -or $null -eq $existingJson -or $existingJson.Trim() -ne $newJson.Trim()) {
        Write-Utf8NoBom -Path $SkillsJsonPath -Content $newJson
        Write-Log "Updated manifest: $SkillsJsonPath" 'Success'
    }

    if ($ManagedSkills -and $ManagedSkills.Count -gt 0) {
        $stateObj = [ordered]@{
            version       = '2.0.0'
            managedSkills = $ManagedSkills
            updatedAt     = (Get-Date).ToString('o')
        }
        if (Test-Path -LiteralPath $StateJsonPath -PathType Leaf) {
            try { (Get-Item -LiteralPath $StateJsonPath -Force).Attributes = 'Archive' } catch {}
        }
        Write-Utf8NoBom -Path $StateJsonPath -Content (($stateObj | ConvertTo-Json -Depth 5) + "`r`n")
        try { (Get-Item -LiteralPath $StateJsonPath -Force).Attributes = 'Hidden, Archive' } catch {}
    } else {
        if (Test-Path -LiteralPath $StateJsonPath -PathType Leaf) {
            Remove-Item -LiteralPath $StateJsonPath -Force
        }
    }
}

function New-ManifestEntryObject {
    param(
        [string]$Path,
        [string[]]$IncludeOnly,
        [object]$Exclude
    )
    $obj = [ordered]@{
        path = $Path
    }
    if ($null -ne $IncludeOnly) {
        $obj['include_only'] = @($IncludeOnly)
    }
    if ($null -ne $Exclude -and @($Exclude).Count -gt 0) {
        $obj['exclude'] = @($Exclude)
    }
    return $obj
}

function Invoke-ManifestSync {
    param(
        [string]$SkillsDir,
        [switch]$ForceWrite
    )

    if (-not (Test-Path -LiteralPath $SkillsDir -PathType Container)) { return }

    $paths = Get-ManifestPathsForSkillsDir -SkillsDir $SkillsDir

    # 1. Auto-migrate any legacy v1 bridged folders back to native reparse points
    $entries = Get-ChildItem -LiteralPath $SkillsDir -Force
    foreach ($entry in $entries) {
        if ($entry.PSIsContainer -and (Test-IsBridgedFolder -Path $entry.FullName)) {
            Write-Log "Migrating legacy v1 bridged skill back to link: $($entry.Name)" 'Info'
            Invoke-RestoreDirectory -DirectoryPath $entry.FullName
        }
    }

    # 2. Scan all directory junctions / symlinks
    $groups = [ordered]@{}
    $freshEntries = Get-ChildItem -LiteralPath $SkillsDir -Force
    foreach ($entry in ($freshEntries | Sort-Object Name)) {
        if (-not (Test-IsReparsePoint -Path $entry.FullName)) { continue }

        $resolved = Resolve-TargetRecursive -Path $entry.FullName
        if (-not $resolved -or (-not (Test-Path -LiteralPath $resolved -PathType Container))) {
            Write-Log "Skipping broken skill link '$($entry.FullName)' -> '$resolved'" 'Warn'
            continue
        }

        $normResolved = Normalize-PathString -Path $resolved
        $parentDir = Normalize-ManifestPath -Path (Split-Path -Path $normResolved -Parent)
        $leafName = Split-Path -Path $normResolved -Leaf

        if (-not $groups.Contains($parentDir)) {
            $groups[$parentDir] = [System.Collections.Generic.List[string]]::new()
        }
        if (-not ($groups[$parentDir] | Where-Object { $_ -ieq $leafName })) {
            $groups[$parentDir].Add($leafName) | Out-Null
        }
    }

    # 3. Load previously managed state
    $state = Read-ManifestState -StateJsonPath $paths.StateJsonPath
    $prevManagedMap = $state.ManagedSkills
    $prevLegacyPaths = $state.LegacyPaths

    # 4. Merge with existing user-authored inherits and entries
    $preservedInherits = $null
    $finalEntries = [System.Collections.Generic.List[object]]::new()
    $handledParents = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $newManagedSkills = [ordered]@{}

    if (Test-Path -LiteralPath $paths.SkillsJsonPath -PathType Leaf) {
        try {
            $existingDoc = Get-Content -LiteralPath $paths.SkillsJsonPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($existingDoc) {
                if ($existingDoc.PSObject.Properties['inherits'] -and $existingDoc.inherits) {
                    $preservedInherits = @($existingDoc.inherits)
                }
                if ($existingDoc.PSObject.Properties['entries'] -and $existingDoc.entries) {
                    foreach ($item in @($existingDoc.entries)) {
                        if (-not $item.path) { continue }
                        $normItemPath = Normalize-ManifestPath -Path $item.path
                        $hasIncludeOnly = ($null -ne $item.PSObject.Properties['include_only'] -and $null -ne $item.include_only)
                        $itemExclude = if ($item.PSObject.Properties['exclude'] -and $item.exclude) { @($item.exclude) } else { $null }

                        if (-not $hasIncludeOnly) {
                            # Unrestricted user entry: preserve untouched
                            $finalEntries.Add($item) | Out-Null
                            if ($groups.Contains($normItemPath) -and ($null -eq $itemExclude -or $itemExclude.Count -eq 0)) {
                                $handledParents.Add($normItemPath) | Out-Null
                            }
                            continue
                        }

                        $handledParents.Add($normItemPath) | Out-Null

                        # Retain user-authored leaves (not previously managed by us)
                        $userLeaves = [System.Collections.Generic.List[string]]::new()
                        $prevSetForParent = if ($prevManagedMap.Contains($normItemPath)) { $prevManagedMap[$normItemPath] } else { $null }
                        $isLegacyParent = $prevLegacyPaths.Contains($normItemPath)

                        foreach ($leaf in @($item.include_only)) {
                            if (-not $leaf) { continue }
                            if ($isLegacyParent) { continue }
                            if ($null -ne $prevSetForParent -and $prevSetForParent.Contains([string]$leaf)) { continue }
                            if (-not ($userLeaves | Where-Object { $_ -ieq $leaf })) {
                                $userLeaves.Add([string]$leaf) | Out-Null
                            }
                        }

                        $juncLeaves = if ($groups.Contains($normItemPath)) { @($groups[$normItemPath]) } else { @() }
                        $onlyManagedHere = [System.Collections.Generic.List[string]]::new()
                        foreach ($jl in $juncLeaves) {
                            if (-not ($userLeaves | Where-Object { $_ -ieq $jl })) {
                                $onlyManagedHere.Add($jl) | Out-Null
                            }
                        }

                        if ($onlyManagedHere.Count -gt 0) {
                            $newManagedSkills[$normItemPath] = @($onlyManagedHere | Sort-Object)
                        }

                        $mergedLeaves = [System.Collections.Generic.List[string]]::new()
                        foreach ($ul in $userLeaves) { $mergedLeaves.Add($ul) | Out-Null }
                        foreach ($ml in $onlyManagedHere) { $mergedLeaves.Add($ml) | Out-Null }

                        if ($mergedLeaves.Count -gt 0) {
                            $finalEntries.Add((New-ManifestEntryObject -Path $normItemPath -IncludeOnly @($mergedLeaves | Sort-Object) -Exclude $itemExclude)) | Out-Null
                        }
                    }
                }
            }
        } catch {
            Write-Log "Could not parse existing $($paths.SkillsJsonPath); regenerating managed entries." 'Warn'
        }
    }

    # 5. Append newly discovered managed entries not already merged above
    foreach ($parent in ($groups.Keys | Sort-Object)) {
        if ($handledParents.Contains($parent)) { continue }
        $sortedLeaves = @($groups[$parent] | Sort-Object)
        $finalEntries.Add((New-ManifestEntryObject -Path $parent -IncludeOnly $sortedLeaves -Exclude $null)) | Out-Null
        $newManagedSkills[$parent] = $sortedLeaves
    }

    Write-ManifestConfigFiles `
        -SkillsJsonPath $paths.SkillsJsonPath `
        -StateJsonPath $paths.StateJsonPath `
        -Inherits $preservedInherits `
        -Entries $finalEntries `
        -ManagedSkills $newManagedSkills `
        -ForceWrite:$ForceWrite
}

function Invoke-ManifestRestore {
    param([string]$SkillsDir)

    if (-not (Test-Path -LiteralPath $SkillsDir -PathType Container)) { return }

    $entries = Get-ChildItem -LiteralPath $SkillsDir -Force
    foreach ($entry in $entries) {
        if ($entry.PSIsContainer -and (Test-IsBridgedFolder -Path $entry.FullName)) {
            Invoke-RestoreDirectory -DirectoryPath $entry.FullName
        }
    }

    $paths = Get-ManifestPathsForSkillsDir -SkillsDir $SkillsDir
    $state = Read-ManifestState -StateJsonPath $paths.StateJsonPath
    $prevManagedMap = $state.ManagedSkills
    $prevLegacyPaths = $state.LegacyPaths

    if (Test-Path -LiteralPath $paths.SkillsJsonPath -PathType Leaf) {
        $preservedInherits = $null
        $remainingEntries = [System.Collections.Generic.List[object]]::new()
        try {
            $existingDoc = Get-Content -LiteralPath $paths.SkillsJsonPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($existingDoc) {
                if ($existingDoc.PSObject.Properties['inherits'] -and $existingDoc.inherits) {
                    $preservedInherits = @($existingDoc.inherits)
                }
                if ($existingDoc.PSObject.Properties['entries'] -and $existingDoc.entries) {
                    foreach ($item in @($existingDoc.entries)) {
                        if (-not $item.path) { continue }
                        $normItemPath = Normalize-ManifestPath -Path $item.path
                        $hasIncludeOnly = ($null -ne $item.PSObject.Properties['include_only'] -and $null -ne $item.include_only)
                        $itemExclude = if ($item.PSObject.Properties['exclude'] -and $item.exclude) { @($item.exclude) } else { $null }

                        if ($prevLegacyPaths.Contains($normItemPath) -and (-not $prevManagedMap.Contains($normItemPath))) {
                            continue
                        } elseif ($hasIncludeOnly -and $prevManagedMap.Contains($normItemPath)) {
                            $managedSet = $prevManagedMap[$normItemPath]
                            $keptLeaves = @($item.include_only | Where-Object { $_ -and (-not $managedSet.Contains([string]$_)) } | Sort-Object)
                            if ($keptLeaves.Count -gt 0) {
                                $remainingEntries.Add((New-ManifestEntryObject -Path $normItemPath -IncludeOnly $keptLeaves -Exclude $itemExclude)) | Out-Null
                            }
                        } else {
                            $remainingEntries.Add($item) | Out-Null
                        }
                    }
                }
            }
        } catch {}

        Write-ManifestConfigFiles `
            -SkillsJsonPath $paths.SkillsJsonPath `
            -StateJsonPath $paths.StateJsonPath `
            -Inherits $preservedInherits `
            -Entries $remainingEntries `
            -ManagedSkills ([ordered]@{})
    } elseif (Test-Path -LiteralPath $paths.StateJsonPath -PathType Leaf) {
        Remove-Item -LiteralPath $paths.StateJsonPath -Force
    }

    Write-Log "Manifest entries cleaned up for: $SkillsDir" 'Success'
}

# ------------------------------------------------------------------------------
# 6. Directory Discovery & Mode Resolution
# ------------------------------------------------------------------------------

function Get-GlobalSkillsDirectory {
    $userHome = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
    if (-not $userHome) { return '' }
    return (Join-Path $userHome ".gemini\config\skills")
}

function Get-SkillSearchDirectories {
    param(
        [string[]]$WorkspaceRoots,
        [switch]$IncludeCurrentDir
    )

    $dirs = [System.Collections.Generic.List[string]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    $globalSkills = Get-GlobalSkillsDirectory
    if ($globalSkills -and (Test-Path -LiteralPath $globalSkills -PathType Container)) {
        $norm = Normalize-PathString -Path $globalSkills
        if ($seen.Add($norm)) { $dirs.Add($globalSkills) | Out-Null }
    }

    $candidateRoots = [System.Collections.Generic.List[string]]::new()
    if ($WorkspaceRoots) {
        foreach ($ws in $WorkspaceRoots) {
            if ($ws) { $candidateRoots.Add($ws) | Out-Null }
        }
    }
    if ($IncludeCurrentDir) {
        $cwd = (Get-Location).Path
        if ($cwd) { $candidateRoots.Add($cwd) | Out-Null }
    }

    foreach ($ws in $candidateRoots) {
        if ($ws -and (Test-Path -LiteralPath $ws -PathType Container)) {
            foreach ($rel in @(".agents\skills", ".gemini\skills")) {
                $candidate = Join-Path $ws $rel
                if (Test-Path -LiteralPath $candidate -PathType Container) {
                    $norm = Normalize-PathString -Path $candidate
                    if ($seen.Add($norm)) { $dirs.Add($candidate) | Out-Null }
                }
            }
        }
    }

    return $dirs
}

function Resolve-EffectiveMode {
    param([string]$DirectoryPath, [string]$RequestedMode)
    if ($RequestedMode -eq 'Manifest') { return 'Manifest' }
    if ($RequestedMode -eq 'HardLink') { return 'HardLink' }

    $normDir = Normalize-PathString -Path $DirectoryPath
    $normGlobal = Normalize-PathString -Path (Get-GlobalSkillsDirectory)
    if ($normGlobal -and ($normDir -ieq $normGlobal)) {
        return 'Manifest'
    }
    return 'HardLink'
}

# ------------------------------------------------------------------------------
# 7. Main Execution Controller
# ------------------------------------------------------------------------------

$workspacesFromHook = @()

if ($HookMode) {
    try {
        if ([System.Console]::IsInputRedirected) {
            $rawInput = [System.Console]::In.ReadToEnd()
            if ($rawInput -and $rawInput.Trim().Length -gt 0) {
                $hookData = $rawInput | ConvertFrom-Json
                if ($hookData.workspacePaths) {
                    $workspacesFromHook = @($hookData.workspacePaths)
                }
            }
        }
    } catch {}
    $Action = 'Bridge'
}

$searchDirs = [System.Collections.Generic.List[string]]::new()

if ($TargetDir -and $TargetDir.Length -gt 0) {
    foreach ($td in $TargetDir) {
        if (Test-Path -LiteralPath $td) { $searchDirs.Add($td) | Out-Null }
    }
} else {
    $foundDirs = Get-SkillSearchDirectories -WorkspaceRoots $workspacesFromHook -IncludeCurrentDir:(-not $HookMode)
    foreach ($fd in $foundDirs) { $searchDirs.Add($fd) | Out-Null }
}

$statusList = [System.Collections.Generic.List[PSCustomObject]]::new()

foreach ($parentDir in $searchDirs) {
    if (-not (Test-Path -LiteralPath $parentDir)) { continue }

    $effectiveMode = Resolve-EffectiveMode -DirectoryPath $parentDir -RequestedMode $Mode

    if ($effectiveMode -eq 'Manifest') {
        if ($Action -eq 'Status' -or $Action -eq 'Scan') {
            $coverageInfo = Get-ManifestCoverageInfo -SkillsDir $parentDir
            $entries = Get-ChildItem -LiteralPath $parentDir -Force
            foreach ($entry in $entries) {
                $itemPath = $entry.FullName
                $isReparse = Test-IsReparsePoint -Path $itemPath
                $isBridged = Test-IsBridgedFolder -Path $itemPath
                if ($isReparse -or $isBridged) {
                    $meta = Read-BridgeMeta -Path $itemPath
                    $linkInfo = if ($isReparse) { Get-LinkTypeAndRawTarget -Path $itemPath } else { @{ LinkType = $meta.originalType; RawTarget = $meta.linkTarget } }
                    $resolved = if ($meta) { $meta.resolvedTarget } else { Resolve-TargetRecursive -Path $itemPath }
                    $statusLabel = if ($isBridged) {
                        'LegacyBridged'
                    } elseif (Test-IsTargetMappedInManifest -CoverageInfo $coverageInfo -ResolvedTargetPath $resolved) {
                        'ManifestMapped'
                    } else {
                        'RawReparsePoint'
                    }
                    $statusList.Add([PSCustomObject]@{
                        Path           = $itemPath
                        Name           = $entry.Name
                        Mode           = 'Manifest'
                        Status         = $statusLabel
                        LinkType       = $linkInfo.LinkType
                        Target         = $linkInfo.RawTarget
                        ResolvedTarget = $resolved
                    })
                }
            }
        } elseif ($Action -eq 'Bridge' -or $Action -eq 'Sync') {
            Invoke-ManifestSync -SkillsDir $parentDir -ForceWrite:$Force
        } elseif ($Action -eq 'Restore') {
            Invoke-ManifestRestore -SkillsDir $parentDir
        }
        continue
    }

    # HardLink mode processing
    $entries = Get-ChildItem -LiteralPath $parentDir -Force
    foreach ($entry in $entries) {
        $itemPath = $entry.FullName
        $isReparse = Test-IsReparsePoint -Path $itemPath
        $isBridged = Test-IsBridgedFolder -Path $itemPath

        if ($Action -eq 'Status' -or $Action -eq 'Scan') {
            if ($isReparse -or $isBridged) {
                $meta = Read-BridgeMeta -Path $itemPath
                $linkInfo = if ($isReparse) { Get-LinkTypeAndRawTarget -Path $itemPath } else { @{ LinkType = $meta.originalType; RawTarget = $meta.linkTarget } }
                $statusList.Add([PSCustomObject]@{
                    Path           = $itemPath
                    Name           = $entry.Name
                    Mode           = 'HardLink'
                    Status         = if ($isBridged) { 'Bridged' } elseif ($isReparse) { 'RawReparsePoint' } else { 'Regular' }
                    LinkType       = $linkInfo.LinkType
                    Target         = $linkInfo.RawTarget
                    ResolvedTarget = if ($meta) { $meta.resolvedTarget } else { Resolve-TargetRecursive -Path $itemPath }
                })
            }
        } elseif ($Action -eq 'Bridge') {
            if ($isReparse) {
                Invoke-BridgeDirectory -DirectoryPath $itemPath
            } elseif ($isBridged -and $Force) {
                Invoke-BridgeDirectory -DirectoryPath $itemPath -ForceBridge
            } elseif ($isBridged) {
                Invoke-SyncDirectory -DirectoryPath $itemPath
            }
        } elseif ($Action -eq 'Sync') {
            if ($isBridged) {
                Invoke-SyncDirectory -DirectoryPath $itemPath
            }
        } elseif ($Action -eq 'Restore') {
            if ($isBridged) {
                Invoke-RestoreDirectory -DirectoryPath $itemPath
            }
        }
    }

    if ($Action -eq 'Bridge' -or $Action -eq 'Sync') {
        Prune-StaleBridgeStateForParent -ParentDir $parentDir
    }
}

if ($HookMode) {
    Write-Output '{}'
} elseif ($Action -eq 'Status' -or $Action -eq 'Scan') {
    if ($statusList.Count -eq 0) {
        Write-Host "No directory junctions or bridged skills found in scanned paths." -ForegroundColor DarkGray
    } else {
        $statusList | Format-Table Name, Mode, Status, LinkType, Path -AutoSize
    }
}
