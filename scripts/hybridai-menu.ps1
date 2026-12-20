<#
.SYNOPSIS
    HybridAI Control Panel - Single Desktop Menu for managing the local AI stack,
    checking VRAM/health, syncing global rules from GitHub, and optimizing repos.
#>
$ErrorActionPreference = "Continue"

$stackHome  = Join-Path $env:USERPROFILE "HybridAIStack"
$scriptsDir = Join-Path $stackHome "scripts"
$stateFile  = Join-Path $stackHome "stack-state.json"

function Get-LiveStatus {
    $port      = 1234
    $overseer  = "Gemini"
    $gpuName   = "Unknown GPU"
    $ver       = "0.4.1"
    $coderMode = "lmstudio"

    if (Test-Path $stateFile) {
        try {
            $st = Get-Content $stateFile -Raw | ConvertFrom-Json
            if ($st.lmStudioPort)     { $port = [int]$st.lmStudioPort }
            if ($st.overseer)         { $overseer = $st.overseer }
            if ($st.gpuName)          { $gpuName = $st.gpuName }
            if ($st.installerVersion) { $ver = $st.installerVersion }
            if ($st.coderMode)        { $coderMode = $st.coderMode }
        } catch { }
    }

    $swarmStatus = "OFF"
    $coderStatus = "OFF"
    try {
        $resp = Invoke-RestMethod -Uri "http://127.0.0.1:$port/v1/models" -TimeoutSec 2
        $ids = @($resp.data | ForEach-Object { $_.id })
        if ($ids -contains "local-swarm") { $swarmStatus = "LOADED" }
        if ($ids -contains "local-coder") { $coderStatus = "LOADED" }
    } catch { }

    if ($coderMode -ne "lmstudio") {
        $coderStatus = "STANDALONE"
    }

    $lastSync = "Never"
    $syncFile = Join-Path $stackHome "last-sync.json"
    if (Test-Path $syncFile) {
        try {
            $sm = Get-Content $syncFile -Raw | ConvertFrom-Json
            if ($sm.source) { $lastSync = $sm.source }
        } catch { }
    }

    return [PSCustomObject]@{
        Version     = $ver
        Overseer    = $overseer
        GpuName     = $gpuName
        SwarmStatus = $swarmStatus
        CoderStatus = $coderStatus
        LastSync    = $lastSync
    }
}

while ($true) {
    Clear-Host
    $status = Get-LiveStatus

    Write-Host "========================================================================" -ForegroundColor Cyan
    Write-Host "  HYBRIDAI CONTROL PANEL (v$($status.Version))" -ForegroundColor Cyan
    Write-Host "========================================================================" -ForegroundColor Cyan
    Write-Host ("  GPU       : {0}" -f $status.GpuName) -ForegroundColor Gray
    Write-Host ("  Overseer  : {0} via T3 Code" -f $status.Overseer) -ForegroundColor Gray
    Write-Host ("  Rules Src : {0}" -f $status.LastSync) -ForegroundColor Gray
    Write-Host -NoNewline "  Models    : local-swarm [" -ForegroundColor Gray
    Write-Host -NoNewline $status.SwarmStatus -ForegroundColor $(if ($status.SwarmStatus -eq "LOADED") { "Green" } else { "Yellow" })
    Write-Host -NoNewline "]  |  local-coder [" -ForegroundColor Gray
    Write-Host -NoNewline $status.CoderStatus -ForegroundColor $(if ($status.CoderStatus -eq "LOADED" -or $status.CoderStatus -eq "STANDALONE") { "Green" } else { "Yellow" })
    Write-Host "]" -ForegroundColor Gray
    Write-Host "========================================================================" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "  [1] Start AI Stack              (Sync GitHub rules + start server + load both models)" -ForegroundColor White
    Write-Host "  [2] Stop AI Stack               (Unload all models & free 16 GB VRAM for gaming)" -ForegroundColor White
    Write-Host "  [3] Health Check & Live Ping    (Check CLIs, VRAM spillover & tool-calling)" -ForegroundColor White
    Write-Host "  [4] Optimize a Coding Project   (Optional: add REPO_MAP.md + t3.json to a repo)" -ForegroundColor White
    Write-Host "  [5] Sync AI Rules from GitHub   (Pull latest rules from TheJarrettHood/Hybrid-AI)" -ForegroundColor White
    Write-Host "  [6] Open HybridAI Folder        (View logs, stack-state.json & STACK_VERSIONS.md)" -ForegroundColor White
    Write-Host "  [Q] Exit" -ForegroundColor DarkGray
    Write-Host ""

    $choice = Read-Host "Select an option (1-6 or Q)"
    Write-Host ""

    switch ($choice.Trim().ToUpper()) {
        "1" {
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $scriptsDir "start-ai-stack.ps1")
            Write-Host ""
            [void](Read-Host "Press [Enter] to return to the HybridAI Control Panel")
        }
        "2" {
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $scriptsDir "stop-ai-stack.ps1")
            Write-Host ""
            [void](Read-Host "Press [Enter] to return to the HybridAI Control Panel")
        }
        "3" {
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $scriptsDir "check-ai-stack.ps1") -LivePing
            Write-Host ""
            [void](Read-Host "Press [Enter] to return to the HybridAI Control Panel")
        }
        "4" {
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $scriptsDir "apply-repo-policies.ps1")
            Write-Host ""
            [void](Read-Host "Press [Enter] to return to the HybridAI Control Panel")
        }
        "5" {
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $scriptsDir "sync-ai-rules.ps1")
            Write-Host ""
            [void](Read-Host "Press [Enter] to return to the HybridAI Control Panel")
        }
        "6" {
            Start-Process explorer.exe $stackHome
        }
        "Q" {
            exit 0
        }
        default {
            Write-Host "Invalid selection. Enter 1-6 or Q." -ForegroundColor Yellow
            Start-Sleep -Seconds 1
        }
    }
}
