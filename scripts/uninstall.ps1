<#
.SYNOPSIS
    Uninstalls antigravity-junction-skill-fix and restores all bridged directories.

.DESCRIPTION
    Rolls back bridged directories back to original NTFS Junctions and removes plugin files
    from global (~/.gemini/config/plugins), workspace (.agents/plugins), or custom target directory.
#>

[CmdletBinding()]
param(
    [switch]$Workspace,
    [string]$CustomTargetDir,
    [switch]$KeepBridges
)

$ErrorActionPreference = 'Stop'

Write-Host "==========================================================" -ForegroundColor Yellow
Write-Host " Uninstalling antigravity-junction-skill-fix" -ForegroundColor Yellow
Write-Host "==========================================================" -ForegroundColor Yellow

$scriptRoot = $PSScriptRoot
$bridgeScript = Join-Path $scriptRoot 'bridge.ps1'

if (-not $KeepBridges -and (Test-Path -LiteralPath $bridgeScript)) {
    Write-Host "Restoring bridged directories back to original Junctions/Symlinks..." -ForegroundColor Cyan
    if ($Workspace) {
        $wsSkillDirs = @()
        foreach ($rel in @('.agents\skills', '.gemini\skills')) {
            $cand = Join-Path (Get-Location) $rel
            if (Test-Path -LiteralPath $cand -PathType Container) { $wsSkillDirs += $cand }
        }
        if ($wsSkillDirs.Count -gt 0) {
            & $bridgeScript -Action Restore -TargetDir $wsSkillDirs -Mode HardLink
        }
    } else {
        & $bridgeScript -Action Restore
    }
}

$userHome = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
$pluginDir = if ($CustomTargetDir) {
    $CustomTargetDir
} elseif ($Workspace) {
    Join-Path (Get-Location) ".agents\plugins\antigravity-junction-skill-fix"
} else {
    Join-Path $userHome ".gemini\config\plugins\antigravity-junction-skill-fix"
}

if (Test-Path -LiteralPath $pluginDir) {
    $resolvedPluginDir = (Resolve-Path -LiteralPath $pluginDir).Path.TrimEnd('\')
    $currentCwd = (Get-Location).Path.TrimEnd('\')
    if ($currentCwd.StartsWith($resolvedPluginDir, [System.StringComparison]::OrdinalIgnoreCase)) {
        Set-Location -LiteralPath $userHome
    }
    Write-Host "Removing installed plugin from: $pluginDir" -ForegroundColor Cyan
    Remove-Item -LiteralPath $pluginDir -Recurse -Force
}

Write-Host "Uninstallation complete. System restored to original state." -ForegroundColor Green
Write-Host "==========================================================" -ForegroundColor Yellow
