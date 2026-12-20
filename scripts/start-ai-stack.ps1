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
            # 124 = timed out. "server start" may keep a background handle, so its callers
            # ignore this code and probe the API instead.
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

    # Append raw details to a rolling debug log, then clean up temporary files when unlocked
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

    # Strip ANSI escape codes and filter out LM Studio internal daemon/authenticator gibberish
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
$swarmKey = $state.swarmModelKey
$coderKey = $state.coderModelKey
$coderMode = if ($state.coderMode) { $state.coderMode } else { "lmstudio" }

if ($SwarmCtx -le 0) { $SwarmCtx = if ($state.swarmCtx) { [int]$state.swarmCtx } else { 16384 } }
if ($CoderCtx -le 0) { $CoderCtx = if ($state.coderCtx) { [int]$state.coderCtx } else { 16384 } }
if ($state.ttlSeconds -and -not $PSBoundParameters.ContainsKey("TtlSeconds")) {
    $TtlSeconds = [int]$state.ttlSeconds
}

Write-Host "[2/4] Ensuring LM Studio API server is running on 127.0.0.1:$port..." -ForegroundColor Yellow
$null = Invoke-LmsQuiet -Arguments @("server", "start", "--port", "$port") -LogPrefix "lms-server" -TimeoutSeconds 20
if (-not (Wait-LmsServer -Port $port)) {
    Write-Host "  [FAIL] LM Studio API server is not answering on 127.0.0.1:$port. Open LM Studio and try again." -ForegroundColor Red
    exit 1
}

$resp = Invoke-RestMethod -Uri "http://127.0.0.1:$port/v1/models" -TimeoutSec 5
$loadedIds = @($resp.data | ForEach-Object { $_.id })

# Load Tier 1: local-swarm
Write-Host -NoNewline "[3/4] Loading Tier 1 (local-swarm: $swarmKey | ctx=$SwarmCtx) " -ForegroundColor Yellow
if ($loadedIds -contains "local-swarm") {
    Write-Host ""
    Write-Host "  [OK] local-swarm is already resident." -ForegroundColor Green
} else {
    $loadArgs1 = @("load", $swarmKey, "--identifier", "local-swarm", "--context-length", "$SwarmCtx", "--parallel", "4", "--gpu", "max")
    if ($TtlSeconds -gt 0) { $loadArgs1 += @("--ttl", "$TtlSeconds") }
    $r1 = Invoke-LmsQuiet -Arguments $loadArgs1 -LogPrefix "lms-load-swarm" -TimeoutSeconds 180 -ShowDots
    if ($r1.ExitCode -ne 0) {
        Write-Host "  [FAIL] Failed to load local-swarm (exit code $($r1.ExitCode))." -ForegroundColor Red
        foreach ($l in ($r1.FilteredOutput | Select-Object -Last 5)) { Write-Host "  $l" -ForegroundColor DarkGray }
        exit 1
    }
    Write-Host "  [OK] local-swarm loaded." -ForegroundColor Green
}

# Load Tier 2: local-coder
if ($coderMode -eq "lmstudio") {
    Write-Host -NoNewline "[4/4] Loading Tier 2 (local-coder: $coderKey | ctx=$CoderCtx) " -ForegroundColor Yellow
    if ($loadedIds -contains "local-coder") {
        Write-Host ""
        Write-Host "  [OK] local-coder is already resident." -ForegroundColor Green
    } else {
        $loadArgs2 = @("load", $coderKey, "--identifier", "local-coder", "--context-length", "$CoderCtx", "--parallel", "1", "--gpu", "max")
        if ($TtlSeconds -gt 0) { $loadArgs2 += @("--ttl", "$TtlSeconds") }
        $r2 = Invoke-LmsQuiet -Arguments $loadArgs2 -LogPrefix "lms-load-coder" -TimeoutSeconds 240 -ShowDots
        if ($r2.ExitCode -ne 0) {
            Write-Host "  [FAIL] Failed to load local-coder (exit code $($r2.ExitCode))." -ForegroundColor Red
            foreach ($l in ($r2.FilteredOutput | Select-Object -Last 5)) { Write-Host "  $l" -ForegroundColor DarkGray }
            exit 1
        }
        Write-Host "  [OK] local-coder loaded." -ForegroundColor Green
    }
} else {
    Write-Host "[4/4] Tier 2 is configured in standalone llama-server mode (port $($state.coderPort))." -ForegroundColor Cyan
    Write-Host "  Start your standalone PrismML llama-server if it is not already running." -ForegroundColor Yellow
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
Write-Host "[DONE] Stack is warm and ready for T3 Code." -ForegroundColor Green
