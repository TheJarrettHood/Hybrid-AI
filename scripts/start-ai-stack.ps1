<#
.SYNOPSIS
    Starts the HybridAI local stack:
    1. Silently syncs latest global AI rules & subagents from GitHub (skips if offline)
    2. Starts standard LM Studio headless server on port 1234
    3. Co-loads local-swarm and local-coder with saved context lengths & 60-min TTL
#>
param(
    [int]$SwarmCtx = 0,
    [int]$CoderCtx = 0,
    [int]$TtlSeconds = 3600,
    [switch]$SkipRuleSync
)

$ErrorActionPreference = "Stop"

function Invoke-NativeSafe {
    param(
        [string]$FilePath,
        [string[]]$Arguments = @(),
        [switch]$StreamOutput
    )
    $prevPref = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        if ($StreamOutput) {
            & $FilePath @Arguments
            $code = $LASTEXITCODE
            return [PSCustomObject]@{ ExitCode = $code; Output = @() }
        } else {
            $out = & $FilePath @Arguments 2>&1
            $code = $LASTEXITCODE
            return [PSCustomObject]@{
                ExitCode = $code
                Output   = @($out | ForEach-Object { $_.ToString() })
            }
        }
    } finally {
        $ErrorActionPreference = $prevPref
    }
}

$stackHome = Join-Path $env:USERPROFILE "HybridAIStack"
$stateFile = Join-Path $stackHome "stack-state.json"
$syncScript = Join-Path $stackHome "scripts\sync-ai-rules.ps1"

Write-Host "============================================================" -ForegroundColor Cyan
Write-Host "  STARTING HYBRIDAI CODING STACK (LOCAL GPU MODELS)" -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan

# Non-blocking reminder if LM Studio Bionic is running
$bionicProc = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
    $_.ProcessName -match "bionic" -or $_.MainWindowTitle -match "LM Studio Bionic"
})
if ($bionicProc.Count -gt 0) {
    Write-Host "[WARN] LM Studio Bionic is running. Continuing automatically, but make any" -ForegroundColor Yellow
    Write-Host "       GPU/Server/Load setting changes in STANDARD LM Studio (not Bionic)." -ForegroundColor Yellow
}

if (-not $SkipRuleSync -and (Test-Path $syncScript)) {
    Write-Host "[1/4] Syncing global AI rules from GitHub..." -ForegroundColor Yellow
    $null = Invoke-NativeSafe -FilePath "powershell.exe" -Arguments @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $syncScript, "-Quiet") -StreamOutput
}

if (-not (Get-Command lms -ErrorAction SilentlyContinue)) {
    $lmsCandidate = Join-Path $env:USERPROFILE ".lmstudio\bin"
    if (Test-Path $lmsCandidate) {
        $env:Path = "$lmsCandidate;$env:Path"
    }
}

if (-not (Get-Command lms -ErrorAction SilentlyContinue)) {
    Write-Host "[FAIL] 'lms' CLI not found. Launch standard LM Studio once or re-run setup." -ForegroundColor Red
    exit 1
}

if (-not (Test-Path $stateFile)) {
    Write-Host "[FAIL] State file not found at $stateFile. Run CLICK_HERE_TO_INSTALL.bat first." -ForegroundColor Red
    exit 1
}

$state = Get-Content $stateFile -Raw | ConvertFrom-Json
$port = if ($state.lmStudioPort) { [int]$state.lmStudioPort } else { 1234 }
$swarmKey = $state.swarmModelKey
$coderKey = $state.coderModelKey
$coderMode = if ($state.coderMode) { $state.coderMode } else { "lmstudio" }

if ($SwarmCtx -le 0) { $SwarmCtx = if ($state.swarmCtx) { [int]$state.swarmCtx } else { 16384 } }
if ($CoderCtx -le 0) { $CoderCtx = if ($state.coderCtx) { [int]$state.coderCtx } else { 16384 } }
if ($state.ttlSeconds -and -not $PSBoundParameters.ContainsKey("TtlSeconds")) {
    $TtlSeconds = [int]$state.ttlSeconds
}

Write-Host "[2/4] Ensuring LM Studio API server is running on 127.0.0.1:$port..." -ForegroundColor Yellow
$srvRes = Invoke-NativeSafe -FilePath "lms" -Arguments @("server", "start", "--port", "$port")
if ($srvRes.Output.Count -gt 0) {
    $srvRes.Output | ForEach-Object { Write-Host "  $_" -ForegroundColor DarkGray }
}
Start-Sleep -Seconds 2

$loadedIds = @()
try {
    $resp = Invoke-RestMethod -Uri "http://127.0.0.1:$port/v1/models" -TimeoutSec 5
    if ($resp.data) {
        $loadedIds = @($resp.data | ForEach-Object { $_.id })
    }
} catch {
    Write-Host "  [WARN] Waiting a moment for LM Studio server to finish initializing..." -ForegroundColor Yellow
    Start-Sleep -Seconds 3
}

# Load Tier 1: local-swarm
Write-Host "[3/4] Loading Tier 1 (local-swarm: $swarmKey | ctx=$SwarmCtx | ttl=${TtlSeconds}s)..." -ForegroundColor Yellow
if ($loadedIds -contains "local-swarm") {
    Write-Host "  [OK] local-swarm is already resident." -ForegroundColor Green
} else {
    $loadArgs1 = @("load", $swarmKey, "--identifier", "local-swarm", "--context-length", "$SwarmCtx", "--gpu", "max")
    if ($TtlSeconds -gt 0) { $loadArgs1 += @("--ttl", "$TtlSeconds") }
    $r1 = Invoke-NativeSafe -FilePath "lms" -Arguments $loadArgs1 -StreamOutput
    if ($r1.ExitCode -ne 0) {
        Write-Host "  [FAIL] lms load failed for local-swarm (exit code $($r1.ExitCode))." -ForegroundColor Red
        exit 1
    }
}

# Load Tier 2: local-coder
if ($coderMode -eq "lmstudio") {
    Write-Host "[4/4] Loading Tier 2 (local-coder: $coderKey | ctx=$CoderCtx | ttl=${TtlSeconds}s)..." -ForegroundColor Yellow
    if ($loadedIds -contains "local-coder") {
        Write-Host "  [OK] local-coder is already resident." -ForegroundColor Green
    } else {
        $loadArgs2 = @("load", $coderKey, "--identifier", "local-coder", "--context-length", "$CoderCtx", "--gpu", "max")
        if ($TtlSeconds -gt 0) { $loadArgs2 += @("--ttl", "$TtlSeconds") }
        $r2 = Invoke-NativeSafe -FilePath "lms" -Arguments $loadArgs2 -StreamOutput
        if ($r2.ExitCode -ne 0) {
            Write-Host "  [FAIL] lms load failed for local-coder (exit code $($r2.ExitCode))." -ForegroundColor Red
            exit 1
        }
    }
} else {
    Write-Host "[4/4] Tier 2 is configured in standalone llama-server mode (port $($state.coderPort))." -ForegroundColor Cyan
    Write-Host "  Start your standalone PrismML llama-server if it is not already running." -ForegroundColor Yellow
}

Write-Host ""
Write-Host "Active LM Studio models (lms ps):" -ForegroundColor Cyan
$null = Invoke-NativeSafe -FilePath "lms" -Arguments @("ps") -StreamOutput

Write-Host ""
Write-Host "[DONE] Stack is warm and ready for T3 Code." -ForegroundColor Green
