<#
.SYNOPSIS
    Starts the HybridAI local scout stack:
    1. Silently syncs latest global AI rules & scout helpers from GitHub (skips if offline)
    2. Starts standard LM Studio headless server on port 1234
    3. Ensures the Qwen3.5 4B scout model is warm (256K/4x64K on 16 GB+ GPUs)
#>
param(
    [int]$SwarmCtx = 0,
    [int]$TtlSeconds = 3600,
    [switch]$SkipRuleSync
)

$ErrorActionPreference = "Stop"

# Runs another HybridAI script in this same console, so its output and prompts are visible.
# Never assign or pipe this call: that would hide the child's output. Read $script:ChildExitCode.
function Invoke-ChildScript {
    param([string]$Path, [string[]]$Arguments = @())
    $prevPref = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $Path @Arguments
        $script:ChildExitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevPref
    }
}

function Invoke-LmsQuiet {
    param(
        [string[]]$Arguments,
        [string]$LogPrefix = "lms",
        [int]$TimeoutSeconds = 180,
        [switch]$ShowDots
    )
    $lmsCmd = Get-Command lms -ErrorAction SilentlyContinue
    if (-not $lmsCmd) {
        return [PSCustomObject]@{ ExitCode = 1; FilteredOutput = @("'lms' CLI not found on PATH."); RawLog = "" }
    }
    $logsFolder = Join-Path $env:USERPROFILE "HybridAIStack\logs"
    if (-not (Test-Path $logsFolder)) { New-Item -ItemType Directory -Force -Path $logsFolder | Out-Null }
    $stamp  = (Get-Date -Format "yyyyMMdd-HHmmss-fff") + "-" + (Get-Random -Maximum 9999)
    $outLog = Join-Path $logsFolder ("{0}-{1}-out.log" -f $LogPrefix, $stamp)
    $errLog = Join-Path $logsFolder ("{0}-{1}-err.log" -f $LogPrefix, $stamp)

    $quotedArgs = @($Arguments | ForEach-Object {
        if ($_ -match '\s') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ }
    }) -join ' '

    $exitCode = 0
    $timedOutMsg = ""
    try {
        $proc = Start-Process -FilePath $lmsCmd.Source `
            -ArgumentList $quotedArgs `
            -WorkingDirectory $env:USERPROFILE `
            -WindowStyle Hidden `
            -RedirectStandardOutput $outLog `
            -RedirectStandardError $errLog `
            -PassThru
        # PowerShell 5.1: cache the handle now, or $proc.ExitCode is $null after exit
        $null = $proc.Handle

        $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
        while (-not $proc.HasExited) {
            if ((Get-Date) -gt $deadline) {
                break
            }
            if ($ShowDots) { Write-Host -NoNewline "." -ForegroundColor DarkGray }
            Start-Sleep -Milliseconds 600
        }
        if ($ShowDots) { Write-Host "" }
        if ($proc.HasExited) {
            $exitCode = $proc.ExitCode
        } else {
            $exitCode = 124
            $timedOutMsg = "Timed out after $TimeoutSeconds seconds: lms $quotedArgs"
        }
    } catch {
        if ($ShowDots) { Write-Host "" }
        return [PSCustomObject]@{ ExitCode = 1; FilteredOutput = @($_.Exception.Message); RawLog = $errLog }
    }

    $rawLines = @()
    foreach ($lf in @($outLog, $errLog)) {
        if (Test-Path $lf) {
            try {
                $txt = Get-Content -Path $lf -ErrorAction SilentlyContinue
                if ($txt) { $rawLines += $txt }
            } catch { }
        }
    }

    $debugLog = Join-Path $logsFolder "lms-debug.log"
    if ($rawLines.Count -gt 0) {
        try {
            $header = "=== $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') | lms $quotedArgs (exit=$exitCode) ==="
            Add-Content -Path $debugLog -Value (@($header) + $rawLines) -ErrorAction SilentlyContinue
        } catch { }
    }
    foreach ($lf in @($outLog, $errLog)) {
        Remove-Item -Path $lf -Force -ErrorAction SilentlyContinue
    }

    $cleanLines = @()
    foreach ($line in $rawLines) {
        $s = ($line -replace '\x1b\[[0-9;?]*[A-Za-z]', '').Trim()
        if ([string]::IsNullOrWhiteSpace($s)) { continue }
        if ($s -match '\[LMSInternal\]|\[LMSAuthenticator\]|\[MultiplexedLLMProvider\]|\[LMStudio\]') { continue }
        if ($s -match '"query"\s*:|"instanceReference"\s*:|Getting descriptor for|Getting model instance info|Listing loaded models|Listing downloaded models|Getting load config stack') { continue }
        $cleanLines += $s
    }
    if ($timedOutMsg) { $cleanLines += $timedOutMsg }

    return [PSCustomObject]@{
        ExitCode       = $exitCode
        FilteredOutput = $cleanLines
        RawLog         = $debugLog
    }
}

function Wait-LmsServer {
    param([int]$Port, [int]$TimeoutSeconds = 30)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        try {
            $null = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/v1/models" -TimeoutSec 5
            return $true
        } catch { Start-Sleep -Seconds 1 }
    } while ((Get-Date) -lt $deadline)
    return $false
}

$stackHome  = Join-Path $env:USERPROFILE "HybridAIStack"
$stateFile  = Join-Path $stackHome "stack-state.json"
$syncScript = Join-Path $stackHome "scripts\sync-ai-rules.ps1"

Write-Host "============================================================" -ForegroundColor Cyan
Write-Host "  STARTING HYBRIDAI SCOUT STACK (LOCAL GPU MODEL)" -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan

$bionicProc = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
    $_.ProcessName -match "bionic" -or $_.MainWindowTitle -match "LM Studio Bionic"
})
if ($bionicProc.Count -gt 0) {
    Write-Host "[WARN] LM Studio Bionic is running. Continuing automatically, but make any" -ForegroundColor Yellow
    Write-Host "       GPU/Server/Load setting changes in STANDARD LM Studio (not Bionic)." -ForegroundColor Yellow
}

if (-not $SkipRuleSync -and (Test-Path $syncScript)) {
    Write-Host "[1/3] Syncing global AI rules from GitHub..." -ForegroundColor Yellow
    Invoke-ChildScript -Path $syncScript -Arguments @("-Quiet")
    if ($script:ChildExitCode -ne 0) {
        Write-Host "  [WARN] Rule sync failed; keeping the rules already installed." -ForegroundColor Yellow
    }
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
$swarmKey = if ($state.swarmModelKey) { $state.swarmModelKey } else { "qwen3.5-4b" }
if ($SwarmCtx -le 0) { $SwarmCtx = if ($state.swarmCtx) { [int]$state.swarmCtx } else { 262144 } }
if ($state.ttlSeconds -and -not $PSBoundParameters.ContainsKey("TtlSeconds")) {
    $TtlSeconds = [int]$state.ttlSeconds
}

Write-Host "[2/3] Ensuring LM Studio API server is running on 127.0.0.1:$port..." -ForegroundColor Yellow
$null = Invoke-LmsQuiet -Arguments @("server", "start", "--port", "$port") -LogPrefix "lms-server" -TimeoutSeconds 20
if (-not (Wait-LmsServer -Port $port)) {
    Write-Host "  [FAIL] LM Studio API server is not answering on 127.0.0.1:$port. Open LM Studio and try again." -ForegroundColor Red
    exit 1
}

$modelsList = @()
try {
    $mResp = Invoke-RestMethod -Uri "http://127.0.0.1:$port/api/v0/models" -TimeoutSec 5
    $modelsList = @($mResp.data)
} catch {
    $mResp = Invoke-RestMethod -Uri "http://127.0.0.1:$port/v1/models" -TimeoutSec 5
    $modelsList = @($mResp.data)
}

$loadedModels = @($modelsList | Where-Object { $_.state -eq "loaded" })
$legacyLoaded = @($loadedModels | Where-Object { $_.id -eq "local-swarm" -or $_.id -eq "local-coder" -or $_.id -like "*bonsai*" })
if ($legacyLoaded.Count -gt 0) {
    Write-Host "  [INFO] Unloading retired/legacy pinned model(s)..." -ForegroundColor Gray
    $null = Invoke-LmsQuiet -Arguments @("unload", "--all") -LogPrefix "lms-unload" -TimeoutSeconds 30
    $loadedModels = @()
}

$scoutLoaded = @($loadedModels | Where-Object { $_.id -eq $swarmKey })
Write-Host "[3/3] Warming scout model ($swarmKey | target ctx=$SwarmCtx)..." -ForegroundColor Yellow
if ($scoutLoaded.Count -ge 1) {
    $ctxLabel = if ($scoutLoaded[0].loaded_context_length) { "ctx=$($scoutLoaded[0].loaded_context_length)" } else { "loaded" }
    Write-Host "  [OK] $swarmKey is already warm ($ctxLabel)." -ForegroundColor Green
} else {
    Write-Host "  [INFO] Loading '$swarmKey' using saved LM Studio defaults..." -ForegroundColor Gray
    try {
        $warmBody = @{
            model            = $swarmKey
            temperature      = 0.1
            max_tokens       = 16
            reasoning_effort = "none"
            messages         = @(@{ role = "user"; content = "Reply: OK" })
        } | ConvertTo-Json -Depth 5
        $null = Invoke-RestMethod -Uri "http://127.0.0.1:$port/v1/chat/completions" -Method Post -ContentType "application/json" -Body $warmBody -TimeoutSec 90
        Write-Host "  [OK] $swarmKey warmed and ready." -ForegroundColor Green
    } catch {
        Write-Host "  [WARN] Could not warm $swarmKey ($($_.Exception.Message)). It will load on first request." -ForegroundColor Yellow
    }
}

Write-Host ""
Write-Host "Models available at http://127.0.0.1:$port/v1/models:" -ForegroundColor Cyan
try {
    $finalModels = Invoke-RestMethod -Uri "http://127.0.0.1:$port/v1/models" -TimeoutSec 5
    foreach ($m in $finalModels.data) {
        Write-Host ("  - {0}" -f $m.id) -ForegroundColor Green
    }
} catch {
    Write-Host "  [WARN] Could not query /v1/models." -ForegroundColor Yellow
}

Write-Host ""
Write-Host "[DONE] Scout stack is warm and ready for T3 Code." -ForegroundColor Green
