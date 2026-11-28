<#
.SYNOPSIS
    Automated Test Suite for antigravity-junction-skill-fix (v2.1.0).

.DESCRIPTION
    Executes comprehensive unit & integration tests covering:
    - Junction detection and recursive resolution
    - HardLink mode: conversion, live sync, incremental sync, severed-hardlink self-healing,
      new-file reverse propagation, SymbolicLink -> Junction restore fallback,
      and zero-pollution external state store + legacy migration + no-op idempotency
    - Manifest mode: non-destructive skills.json generation, user entry preservation,
      legacy v1 bridge auto-migration, and clean manifest restore
#>

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$testDir = Join-Path $PSScriptRoot "temp_test_sandbox"
$stateFile = Join-Path $testDir "bridge_state.json"
$bridgeScript = Join-Path (Join-Path $PSScriptRoot "..") "scripts\bridge.ps1"

Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host " Running antigravity-junction-skill-fix v2.1 Test Suite" -ForegroundColor Cyan
Write-Host "==========================================================" -ForegroundColor Cyan

if (Test-Path -LiteralPath $testDir) {
    Remove-Item -LiteralPath $testDir -Recurse -Force
}
New-Item -ItemType Directory -Path $testDir -Force | Out-Null

$passCount = 0
$failCount = 0

function Assert-Test {
    param([string]$Name, [bool]$Condition, [string]$Details = '')
    if ($Condition) {
        Write-Host "  [PASS] $Name" -ForegroundColor Green
        $script:passCount++
    } else {
        Write-Host "  [FAIL] ${Name} - $Details" -ForegroundColor Red
        $script:failCount++
    }
}

try {
    # --------------------------------------------------------------------------
    # Setup test directory layout
    # --------------------------------------------------------------------------
    $mockSkillsDir = Join-Path $testDir "skills"
    $realAppDir = Join-Path $testDir "app_install\v1\my-skill"
    $hopDir = Join-Path $testDir "intermediate_hop\hop-skill"

    New-Item -ItemType Directory -Path $mockSkillsDir -Force | Out-Null
    New-Item -ItemType Directory -Path $realAppDir -Force | Out-Null
    New-Item -ItemType Directory -Path (Split-Path $hopDir) -Force | Out-Null

    $skillMdContent = "# Test Skill`nThis is a test skill content."
    Set-Content -LiteralPath (Join-Path $realAppDir "SKILL.md") -Value $skillMdContent -Encoding UTF8
    New-Item -ItemType Directory -Path (Join-Path $realAppDir "scripts") -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $realAppDir "scripts\run.cmd") -Value "@echo test" -Encoding UTF8
    New-Item -ItemType Directory -Path (Join-Path $realAppDir ".git\objects\pack") -Force | Out-Null
    $gitPackFile = Join-Path $realAppDir ".git\objects\pack\dummy.pack"
    Set-Content -LiteralPath $gitPackFile -Value "packdata" -Encoding UTF8
    (Get-Item -LiteralPath $gitPackFile -Force).Attributes = 'ReadOnly, Archive'
    $roDocFile = Join-Path $realAppDir "readonly_doc.txt"
    Set-Content -LiteralPath $roDocFile -Value "readonly-doc" -Encoding UTF8
    (Get-Item -LiteralPath $roDocFile -Force).Attributes = 'ReadOnly, Archive'

    cmd /c "mklink /J `"$hopDir`" `"$realAppDir`"" 2>&1 | Out-Null
    $junctionSkill = Join-Path $mockSkillsDir "test-skill"
    cmd /c "mklink /J `"$junctionSkill`" `"$hopDir`"" 2>&1 | Out-Null

    Write-Host "`nTest Group 1: Detection & Multi-Hop Resolution" -ForegroundColor Yellow
    $item = Get-Item -LiteralPath $junctionSkill -Force
    $isReparse = (($item.Attributes.value__ -band 1024) -ne 0)
    Assert-Test -Name "Junction identified as ReparsePoint" -Condition $isReparse

    & $bridgeScript -Action Scan -TargetDir $mockSkillsDir -Mode HardLink -StateFile $stateFile

    # --------------------------------------------------------------------------
    # Test Group 2: Bridge Conversion
    # --------------------------------------------------------------------------
    Write-Host "`nTest Group 2: Bridge Conversion to Real Directory (HardLink Mode)" -ForegroundColor Yellow
    & $bridgeScript -Action Bridge -TargetDir $mockSkillsDir -Mode HardLink -StateFile $stateFile

    $bridgedItem = Get-Item -LiteralPath $junctionSkill -Force
    $isNowReparse = (($bridgedItem.Attributes.value__ -band 1024) -ne 0)
    $hasSkillMd = Test-Path -LiteralPath (Join-Path $junctionSkill "SKILL.md")
    $hasInFolderMeta = Test-Path -LiteralPath (Join-Path $junctionSkill ".bridge_meta.json")
    $hasExternalState = Test-Path -LiteralPath $stateFile

    Assert-Test -Name "ReparsePoint converted to real directory (d----)" -Condition (-not $isNowReparse)
    Assert-Test -Name "SKILL.md exists in bridged directory" -Condition $hasSkillMd
    Assert-Test -Name "No .bridge_meta.json inside bridged directory (zero-pollution)" -Condition (-not $hasInFolderMeta)
    Assert-Test -Name "External state store file created" -Condition $hasExternalState
    Assert-Test -Name ".git directory excluded from bridged directory" -Condition (-not (Test-Path -LiteralPath (Join-Path $junctionSkill ".git")))
    Assert-Test -Name "ReadOnly file bridged into directory" -Condition (Test-Path -LiteralPath (Join-Path $junctionSkill "readonly_doc.txt"))

    $stateDoc = Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json
    $metaProp = $stateDoc.bridges.PSObject.Properties | Where-Object { $_.Name -ieq $junctionSkill } | Select-Object -First 1
    $meta = if ($metaProp) { $metaProp.Value } else { $null }
    Assert-Test -Name "External state contains entry for bridged skill" -Condition ($null -ne $meta)
    Assert-Test -Name "Metadata recorded originalType as Junction" -Condition ($null -ne $meta -and $meta.originalType -eq 'Junction')
    Assert-Test -Name "Metadata resolved 2-hop target to realAppDir" -Condition ($null -ne $meta -and $meta.resolvedTarget -ieq $realAppDir)
    Assert-Test -Name "Metadata used HardLink bridgeMode" -Condition ($null -ne $meta -and $meta.bridgeMode -eq 'HardLink')
    Assert-Test -Name "Metadata v2.1.0 includes syncedFiles without .bridge_meta.json" -Condition ($null -ne $meta -and $meta.version -eq '2.1.0' -and @($meta.syncedFiles).Count -ge 2 -and (-not (@($meta.syncedFiles) -contains '.bridge_meta.json')))

    # --------------------------------------------------------------------------
    # Test Group 3: Hardlink Live Synchronization Test
    # --------------------------------------------------------------------------
    Write-Host "`nTest Group 3: Hardlink Live Synchronization" -ForegroundColor Yellow
    $newContent = "# Modified Content Live"
    Set-Content -LiteralPath (Join-Path $realAppDir "SKILL.md") -Value $newContent -Encoding UTF8
    $bridgedContent = Get-Content -LiteralPath (Join-Path $junctionSkill "SKILL.md") -Raw
    Assert-Test -Name "Source edit instantly visible in bridged file (NTFS Hardlink)" -Condition ($bridgedContent.Trim() -eq $newContent)

    # --------------------------------------------------------------------------
    # Test Group 4: Incremental File Sync & Pruning
    # --------------------------------------------------------------------------
    Write-Host "`nTest Group 4: Incremental Sync for Newly Added & Deleted Upstream Files" -ForegroundColor Yellow
    Set-Content -LiteralPath (Join-Path $realAppDir "extra_file.txt") -Value "extra" -Encoding UTF8
    Assert-Test -Name "New file not yet in bridge before sync" -Condition (-not (Test-Path -LiteralPath (Join-Path $junctionSkill "extra_file.txt")))

    & $bridgeScript -Action Sync -TargetDir $mockSkillsDir -Mode HardLink -StateFile $stateFile
    Assert-Test -Name "New file bridged after Sync" -Condition (Test-Path -LiteralPath (Join-Path $junctionSkill "extra_file.txt"))

    $nestedSrcDir = Join-Path $realAppDir "sub\deep"
    New-Item -ItemType Directory -Path $nestedSrcDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $nestedSrcDir "nested.txt") -Value "nested" -Encoding UTF8
    & $bridgeScript -Action Sync -TargetDir $mockSkillsDir -Mode HardLink -StateFile $stateFile
    Assert-Test -Name "Nested directory synced into bridge" -Condition (Test-Path -LiteralPath (Join-Path $junctionSkill "sub\deep\nested.txt"))

    Remove-Item -LiteralPath (Join-Path $realAppDir "sub") -Recurse -Force
    & $bridgeScript -Action Sync -TargetDir $mockSkillsDir -Mode HardLink -StateFile $stateFile
    Assert-Test -Name "Deleted nested directory pruned cleanly on Sync" -Condition (-not (Test-Path -LiteralPath (Join-Path $junctionSkill "sub")))

    # --------------------------------------------------------------------------
    # Test Group 5: Force Rebuild
    # --------------------------------------------------------------------------
    Write-Host "`nTest Group 5: Force Rebuild" -ForegroundColor Yellow
    Remove-Item -LiteralPath (Join-Path $junctionSkill "SKILL.md") -Force
    Set-Content -LiteralPath (Join-Path $junctionSkill "SKILL.md") -Value "corrupted-standalone" -Encoding UTF8
    & $bridgeScript -Action Bridge -TargetDir $mockSkillsDir -Mode HardLink -Force -StateFile $stateFile
    $rebuiltContent = (Get-Content -LiteralPath (Join-Path $junctionSkill "SKILL.md") -Raw).Trim()
    Assert-Test -Name "Bridge -Force rebuilds severed/corrupted bridge files from upstream" -Condition ($rebuiltContent -eq $newContent)

    # --------------------------------------------------------------------------
    # Test Group 6: v2.x HardLink Bug Fixes (Reverse Sync, Self-Healing, Fallback)
    # --------------------------------------------------------------------------
    Write-Host "`nTest Group 6: HardLink Bug Fixes (Reverse Sync, Self-Healing, Restore Fallback)" -ForegroundColor Yellow

    # 6a. Newly created file inside bridged directory should reverse-propagate to upstream
    $agentAddedPath = Join-Path $junctionSkill "scripts\agent_added.ps1"
    Set-Content -LiteralPath $agentAddedPath -Value "Write-Output 'agent'" -Encoding UTF8
    & $bridgeScript -Action Sync -TargetDir $mockSkillsDir -Mode HardLink -StateFile $stateFile
    $upstreamAddedPath = Join-Path $realAppDir "scripts\agent_added.ps1"
    Assert-Test -Name "New file created in bridge reverse-propagates to upstream" -Condition (Test-Path -LiteralPath $upstreamAddedPath)

    # 6b. Severed hardlink via atomic write in bridge with newer timestamp should heal & keep newer edit
    Start-Sleep -Milliseconds 150
    $atomicContent = "# Atomic Write Newer Edit"
    Remove-Item -LiteralPath (Join-Path $junctionSkill "SKILL.md") -Force
    Set-Content -LiteralPath (Join-Path $junctionSkill "SKILL.md") -Value $atomicContent -Encoding UTF8
    & $bridgeScript -Action Sync -TargetDir $mockSkillsDir -Mode HardLink -StateFile $stateFile
    $upstreamAfterHeal = (Get-Content -LiteralPath (Join-Path $realAppDir "SKILL.md") -Raw).Trim()
    Assert-Test -Name "Severed hardlink healed & newer bridge edit preserved in upstream" -Condition ($upstreamAfterHeal -eq $atomicContent)
    Set-Content -LiteralPath (Join-Path $realAppDir "SKILL.md") -Value "# Live Check After Heal" -Encoding UTF8
    $bridgeAfterHeal = (Get-Content -LiteralPath (Join-Path $junctionSkill "SKILL.md") -Raw).Trim()
    Assert-Test -Name "Healed hardlink is live-linked again" -Condition ($bridgeAfterHeal -eq "# Live Check After Heal")

    # 6c. Restore fallback when originalType is SymbolicLink (unprivileged environments fall back to Junction)
    (Get-Item -LiteralPath $stateFile -Force).Attributes = 'Archive'
    $tamperedState = Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json
    $entryProp = $tamperedState.bridges.PSObject.Properties | Where-Object { $_.Name -ieq $junctionSkill } | Select-Object -First 1
    $entryProp.Value.originalType = 'SymbolicLink'
    Set-Content -LiteralPath $stateFile -Value ($tamperedState | ConvertTo-Json -Depth 6) -Encoding UTF8
    & $bridgeScript -Action Restore -TargetDir $mockSkillsDir -Mode HardLink -StateFile $stateFile

    $restoredItem = Get-Item -LiteralPath $junctionSkill -Force
    $isRestoredReparse = (($restoredItem.Attributes.value__ -band 1024) -ne 0)
    $stateRemovedOnRestore = (-not (Test-Path -LiteralPath $stateFile))
    if (-not $stateRemovedOnRestore) {
        $afterRestoreDoc = Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json
        $stillPresent = $afterRestoreDoc.bridges.PSObject.Properties | Where-Object { $_.Name -ieq $junctionSkill }
        $stateRemovedOnRestore = ($null -eq $stillPresent)
    }
    Assert-Test -Name "Restore falls back cleanly to Junction when SymbolicLink requires elevation" -Condition $isRestoredReparse
    Assert-Test -Name "Restore removes entry from external state store" -Condition $stateRemovedOnRestore
    Assert-Test -Name "Source files completely intact after restore" -Condition (Test-Path -LiteralPath (Join-Path $realAppDir "SKILL.md"))
    $roAttr = (Get-Item -LiteralPath $roDocFile -Force).Attributes
    Assert-Test -Name "Upstream ReadOnly attribute preserved after restore" -Condition (($roAttr -band [System.IO.FileAttributes]::ReadOnly) -ne 0)

    # Clear ReadOnly so sandbox cleanup succeeds cleanly
    (Get-Item -LiteralPath $gitPackFile -Force).Attributes = 'Archive'
    (Get-Item -LiteralPath $roDocFile -Force).Attributes = 'Archive'

    # --------------------------------------------------------------------------
    # Test Group 7: Manifest Mode (Non-Destructive skills.json + v1 Migration)
    # --------------------------------------------------------------------------
    Write-Host "`nTest Group 7: Manifest Mode, Legacy v1 Auto-Migration & User Entry Preservation" -ForegroundColor Yellow
    $globalMockRoot = Join-Path $testDir "global_config"
    $globalMockSkills = Join-Path $globalMockRoot "skills"
    $upstreamRoot = Join-Path $testDir "upstream_store"
    $skillA = Join-Path $upstreamRoot "skill-alpha"
    $skillB = Join-Path $upstreamRoot "skill-beta"

    New-Item -ItemType Directory -Path $globalMockSkills, $skillA, $skillB -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $skillA "SKILL.md") -Value "---`nname: skill-alpha`ndescription: alpha`n---`nBody" -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $skillB "SKILL.md") -Value "---`nname: skill-beta`ndescription: beta`n---`nBody" -Encoding UTF8

    # Create skill-alpha as a legacy v1 bridged folder (real dir + .bridge_meta.json without syncedFiles)
    $legacyBridgedAlpha = Join-Path $globalMockSkills "skill-alpha"
    New-Item -ItemType Directory -Path $legacyBridgedAlpha -Force | Out-Null
    New-Item -ItemType HardLink -Path (Join-Path $legacyBridgedAlpha "SKILL.md") -Target (Join-Path $skillA "SKILL.md") | Out-Null
    $v1Meta = @{
        version        = '1.0.0'
        originalType   = 'SymbolicLink'
        linkTarget     = $skillA
        resolvedTarget = $skillA
        bridgeMode     = 'HardLink'
    } | ConvertTo-Json -Depth 3
    Set-Content -LiteralPath (Join-Path $legacyBridgedAlpha ".bridge_meta.json") -Value $v1Meta -Encoding UTF8

    # Create skill-beta as a normal NTFS Junction
    $juncBeta = Join-Path $globalMockSkills "skill-beta"
    cmd /c "mklink /J `"$juncBeta`" `"$skillB`"" 2>&1 | Out-Null

    # Create pre-existing user-authored skills.json with custom entry, inherits, AND a manual sibling in same parent
    $userSkillsJsonPath = Join-Path $globalMockRoot "skills.json"
    $normUpstreamRoot = ($upstreamRoot -replace '\\', '/')
    $userJsonObj = @{
        inherits = @(@{ path = "~/shared/skills.json" })
        entries  = @(
            @{ path = "~/custom-user-skills" },
            @{ path = $normUpstreamRoot; include_only = @("manual-sibling-skill") }
        )
    } | ConvertTo-Json -Depth 4
    Set-Content -LiteralPath $userSkillsJsonPath -Value $userJsonObj -Encoding UTF8

    # Run Manifest Mode Bridge
    & $bridgeScript -Action Bridge -TargetDir $globalMockSkills -Mode Manifest -StateFile $stateFile

    $alphaAfter = Get-Item -LiteralPath $legacyBridgedAlpha -Force
    $betaAfter = Get-Item -LiteralPath $juncBeta -Force
    Assert-Test -Name "Legacy v1 bridged skill auto-migrated back to ReparsePoint" -Condition ((($alphaAfter.Attributes.value__ -band 1024) -ne 0))
    Assert-Test -Name "Native Junction skill-beta kept untouched on disk" -Condition ((($betaAfter.Attributes.value__ -band 1024) -ne 0))

    $manifestDoc = Get-Content -LiteralPath $userSkillsJsonPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $managedEntry = @($manifestDoc.entries) | Where-Object { $_.path -eq $normUpstreamRoot }
    $userEntry = @($manifestDoc.entries) | Where-Object { $_.path -eq '~/custom-user-skills' }

    Assert-Test -Name "skills.json preserved user inherits" -Condition (@($manifestDoc.inherits).Count -eq 1)
    Assert-Test -Name "skills.json preserved custom user entry" -Condition ($null -ne $userEntry)
    Assert-Test -Name "skills.json merged manual sibling and junction skills in same parent" -Condition ($null -ne $managedEntry -and (@($managedEntry.include_only) -contains 'manual-sibling-skill') -and (@($managedEntry.include_only) -contains 'skill-alpha') -and (@($managedEntry.include_only) -contains 'skill-beta'))

    # Run Manifest Mode Restore
    & $bridgeScript -Action Restore -TargetDir $globalMockSkills -Mode Manifest -StateFile $stateFile
    $manifestAfterRestore = Get-Content -LiteralPath $userSkillsJsonPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $managedAfterRestore = @($manifestAfterRestore.entries) | Where-Object { $_.path -eq $normUpstreamRoot }
    $userAfterRestore = @($manifestAfterRestore.entries) | Where-Object { $_.path -eq '~/custom-user-skills' }
    Assert-Test -Name "Manifest Restore kept manual sibling in shared parent entry" -Condition ($null -ne $managedAfterRestore -and (@($managedAfterRestore.include_only) -contains 'manual-sibling-skill') -and (-not (@($managedAfterRestore.include_only) -contains 'skill-alpha')) -and (-not (@($managedAfterRestore.include_only) -contains 'skill-beta')))
    Assert-Test -Name "Manifest Restore preserved custom user entry" -Condition ($null -ne $userAfterRestore)

    # --------------------------------------------------------------------------
    # Test Group 8: Zero-Pollution Legacy Migration, Exclusion & No-Op Sync
    # --------------------------------------------------------------------------
    Write-Host "`nTest Group 8: Zero-Pollution Legacy Migration, Exclusion & No-Op Sync" -ForegroundColor Yellow
    $wsSkillsDir = Join-Path $testDir "ws_skills"
    $wsUpRoot = Join-Path $testDir "ws_upstream"
    $wsUpSkill = Join-Path $wsUpRoot "legacy-skill"
    $wsBridgeSkill = Join-Path $wsSkillsDir "legacy-skill"

    New-Item -ItemType Directory -Path $wsSkillsDir, $wsUpSkill, $wsBridgeSkill -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $wsUpSkill "SKILL.md") -Value "---`nname: legacy-skill`ndescription: test`n---`nBody" -Encoding UTF8
    # Simulate stray .bridge_meta.json accidentally present in upstream
    Set-Content -LiteralPath (Join-Path $wsUpSkill ".bridge_meta.json") -Value '{"stray":true}' -Encoding UTF8

    # Create legacy v2.0 bridged folder with in-folder .bridge_meta.json
    Copy-Item -LiteralPath (Join-Path $wsUpSkill "SKILL.md") -Destination (Join-Path $wsBridgeSkill "SKILL.md") -Force
    $upSkillMd = Get-Item -LiteralPath (Join-Path $wsUpSkill "SKILL.md") -Force
    (Get-Item -LiteralPath (Join-Path $wsBridgeSkill "SKILL.md") -Force).LastWriteTimeUtc = $upSkillMd.LastWriteTimeUtc
    $legacyV2Meta = @{
        version        = '2.0.0'
        originalType   = 'Junction'
        linkTarget     = $wsUpSkill
        resolvedTarget = $wsUpSkill
        bridgedAt      = (Get-Date).AddMinutes(-5).ToString('o')
        lastSyncAt     = (Get-Date).AddMinutes(-5).ToString('o')
        bridgeMode     = 'Copy'
        syncedFiles    = @('.bridge_meta.json', 'SKILL.md')
    } | ConvertTo-Json -Depth 4
    Set-Content -LiteralPath (Join-Path $wsBridgeSkill ".bridge_meta.json") -Value $legacyV2Meta -Encoding UTF8
    (Get-Item -LiteralPath (Join-Path $wsBridgeSkill ".bridge_meta.json") -Force).Attributes = 'Hidden, Archive'

    & $bridgeScript -Action Sync -TargetDir $wsSkillsDir -Mode HardLink -StateFile $stateFile

    $legacyMetaGone = (-not (Test-Path -LiteralPath (Join-Path $wsBridgeSkill ".bridge_meta.json")))
    $stateAfterMig = Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json
    $migProp = $stateAfterMig.bridges.PSObject.Properties | Where-Object { $_.Name -ieq $wsBridgeSkill } | Select-Object -First 1
    $migEntry = if ($migProp) { $migProp.Value } else { $null }

    Assert-Test -Name "Legacy in-folder .bridge_meta.json removed after migration" -Condition $legacyMetaGone
    Assert-Test -Name "Migrated entry saved in external state store as v2.1.0" -Condition ($null -ne $migEntry -and $migEntry.version -eq '2.1.0')
    Assert-Test -Name "Upstream stray .bridge_meta.json excluded from syncedFiles" -Condition ($null -ne $migEntry -and (@($migEntry.syncedFiles) -contains 'SKILL.md') -and (-not (@($migEntry.syncedFiles) -contains '.bridge_meta.json')))
    Assert-Test -Name "Upstream stray .bridge_meta.json itself left untouched" -Condition (Test-Path -LiteralPath (Join-Path $wsUpSkill ".bridge_meta.json"))

    # No-op sync idempotency: state file timestamp and lastSyncAt must not change
    $stateMtimeBefore = (Get-Item -LiteralPath $stateFile -Force).LastWriteTimeUtc
    $syncAtBefore = $migEntry.lastSyncAt
    Start-Sleep -Milliseconds 200
    & $bridgeScript -Action Sync -TargetDir $wsSkillsDir -Mode HardLink -StateFile $stateFile
    $stateMtimeAfter = (Get-Item -LiteralPath $stateFile -Force).LastWriteTimeUtc
    $stateAfterNoOp = Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json
    $noOpProp = $stateAfterNoOp.bridges.PSObject.Properties | Where-Object { $_.Name -ieq $wsBridgeSkill } | Select-Object -First 1
    $syncAtAfter = if ($noOpProp) { $noOpProp.Value.lastSyncAt } else { $null }

    Assert-Test -Name "No-op sync does not rewrite external state file" -Condition ($stateMtimeAfter -eq $stateMtimeBefore -and $syncAtAfter -eq $syncAtBefore)

    # Replacing bridged dir externally with a fresh Junction while stale state exists -> Status=RawReparsePoint, Bridge re-bridges
    Remove-Item -LiteralPath $wsBridgeSkill -Recurse -Force
    cmd /c "mklink /J `"$wsBridgeSkill`" `"$wsUpSkill`"" 2>&1 | Out-Null
    $statusText = (& $bridgeScript -Action Status -TargetDir $wsSkillsDir -Mode HardLink -StateFile $stateFile | Out-String)
    Assert-Test -Name "Status identifies fresh Junction as RawReparsePoint despite stale state" -Condition ($statusText -match 'RawReparsePoint' -and $statusText -notmatch '\bBridged\b')

    & $bridgeScript -Action Bridge -TargetDir $wsSkillsDir -Mode HardLink -StateFile $stateFile
    $rebridgedAttr = (Get-Item -LiteralPath $wsBridgeSkill -Force).Attributes.value__
    Assert-Test -Name "Bridge re-converts replaced Junction without creating .bridge_meta.json" -Condition ((($rebridgedAttr -band 1024) -eq 0) -and (-not (Test-Path -LiteralPath (Join-Path $wsBridgeSkill ".bridge_meta.json"))))

    # Deleting bridged folder prunes stale entry on Sync
    Remove-Item -LiteralPath $wsBridgeSkill -Recurse -Force
    & $bridgeScript -Action Sync -TargetDir $wsSkillsDir -Mode HardLink -StateFile $stateFile
    $prunedCleanly = (-not (Test-Path -LiteralPath $stateFile))
    if (-not $prunedCleanly) {
        $docAfterPrune = Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json
        $leftover = $docAfterPrune.bridges.PSObject.Properties | Where-Object { $_.Name -ieq $wsBridgeSkill }
        $prunedCleanly = ($null -eq $leftover)
    }
    Assert-Test -Name "Deleting bridged folder prunes stale state entry on Sync" -Condition $prunedCleanly

} finally {
    if (Test-Path -LiteralPath $testDir) {
        Remove-Item -LiteralPath $testDir -Recurse -Force
    }
}

Write-Host "`n==========================================================" -ForegroundColor Cyan
Write-Host " Test Summary: $passCount Passed, $failCount Failed" -ForegroundColor $(if ($failCount -eq 0) { 'Green' } else { 'Red' })
Write-Host "==========================================================" -ForegroundColor Cyan

if ($failCount -gt 0) {
    exit 1
} else {
    exit 0
}
