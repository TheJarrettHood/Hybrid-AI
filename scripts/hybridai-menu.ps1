<#
.SYNOPSIS
    HybridAI Control Panel - Single Desktop Menu for managing the local scout stack,
    checking GPU memory/health, syncing global rules from GitHub, and optimizing repos.
#>
$ErrorActionPreference = "Continue"

$stackHome  = Join-Path $env:USERPROFILE "HybridAIStack"
$scriptsDir = Join-Path $stackHome "scripts"
$stateFile  = Join-Path $stackHome "stack-state.json"

function Get-LiveStatus {
    $port     = 1234
    $overseer = "Gemini"
    $gpuName  = "Unknown GPU"
    $ver      = "0.4.1"
    $swarmKey = "qwen3.5-4b"
    $parallel = 4

    if (Test-Path $stateFile) {
        try {
            $st = Get-Content $stateFile -Raw | ConvertFrom-Json
            if ($st.lmStudioPort)     { $port = [int]$st.lmStudioPort }
            if ($st.overseer)         { $overseer = $st.overseer }
            if ($st.gpuName)          { $gpuName = $st.gpuName }
            if ($st.installerVersion) { $ver = $st.installerVersion }
            if ($st.swarmModelKey)    { $swarmKey = $st.swarmModelKey }
            if ($st.swarmParallel)    { $parallel = [int]$st.swarmParallel }
        } catch { }
    }

    $swarmStatus = "OFF"
    try {
        $resp = Invoke-RestMethod -Uri "http://127.0.0.1:$port/api/v0/models" -TimeoutSec 2
        $swItem = @($resp.data) | Where-Object { $_.id -eq $swarmKey } | Select-Object -First 1
        if ($swItem) {
            if ($swItem.state -eq "loaded") {
                $k = if ($swItem.loaded_context_length) { [math]::Round([int]$swItem.loaded_context_length / 1024) } else { 0 }
                $swarmStatus = if ($k -gt 0) { "LOADED (${k}K / ${parallel}x)" } else { "LOADED" }
            } else {
                $swarmStatus = "READY"
            }
        }
    } catch {
        try {
            $resp = Invoke-RestMethod -Uri "http://127.0.0.1:$port/v1/models" -TimeoutSec 2
            $ids = @($resp.data | ForEach-Object { $_.id })
            if ($ids -contains $swarmKey) { $swarmStatus = "READY" }
        } catch { }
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
        SwarmKey    = $swarmKey
        SwarmStatus = $swarmStatus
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
    Write-Host ("  Main AI   : {0} via T3 Code" -f $status.Overseer) -ForegroundColor Gray
    Write-Host ("  Rules Src : {0}" -f $status.LastSync) -ForegroundColor Gray
    Write-Host -NoNewline ("  Scouts    : {0} [" -f $status.SwarmKey) -ForegroundColor Gray
    Write-Host -NoNewline $status.SwarmStatus -ForegroundColor $(if ($status.SwarmStatus -like "LOADED*") { "Green" } elseif ($status.SwarmStatus -eq "READY") { "Cyan" } else { "Yellow" })
    Write-Host "]" -ForegroundColor Gray
    Write-Host "========================================================================" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "  [1] Start AI Stack              (Sync GitHub rules + start server + warm scout model)" -ForegroundColor White
    Write-Host "  [2] Stop AI Stack               (Unload model & free GPU memory for gaming)" -ForegroundColor White
    Write-Host "  [3] Health Check & Live Ping    (Check CLIs, GPU memory & parallel scouts)" -ForegroundColor White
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
