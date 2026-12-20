<#
.SYNOPSIS
    Instantly unloads all local models from GPU VRAM (e.g., before gaming).
#>
$ErrorActionPreference = "Continue"

function Invoke-NativeSafe {
    param([string]$FilePath, [string[]]$Arguments = @())
    $prevPref = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $out = & $FilePath @Arguments 2>&1
        $code = $LASTEXITCODE
        return [PSCustomObject]@{
            ExitCode = $code
            Output   = @($out | ForEach-Object { $_.ToString() })
        }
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

Write-Host "============================================================" -ForegroundColor Cyan
Write-Host "  STOPPING HYBRIDAI STACK (FLUSHING ALL GPU VRAM)" -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan

$coderMode = "lmstudio"
$coderPort = 1235
$stateFile = Join-Path $env:USERPROFILE "HybridAIStack\stack-state.json"
if (Test-Path $stateFile) {
    try {
        $st = Get-Content $stateFile -Raw | ConvertFrom-Json
        if ($st.coderMode) { $coderMode = $st.coderMode }
        if ($st.coderPort) { $coderPort = [int]$st.coderPort }
    } catch { }
}
$flushed = $false

if (-not (Get-Command lms -ErrorAction SilentlyContinue)) {
    $lmsCandidate = Join-Path $env:USERPROFILE ".lmstudio\bin"
    if (Test-Path $lmsCandidate) {
        $env:Path = "$lmsCandidate;$env:Path"
    }
}

if (Get-Command lms -ErrorAction SilentlyContinue) {
    Write-Host "[1/2] Unloading all models from LM Studio..." -ForegroundColor Yellow
    $uRes = Invoke-LmsQuiet -Arguments @("unload", "--all") -LogPrefix "lms-unload" -TimeoutSeconds 30
    if ($uRes.FilteredOutput.Count -gt 0) {
        foreach ($line in $uRes.FilteredOutput) { Write-Host "  $line" -ForegroundColor Gray }
    } else {
        Write-Host "  [OK] Unload command completed." -ForegroundColor Green
    }
    Write-Host "[2/2] Checking remaining resident models..." -ForegroundColor Yellow
    $psRes = Invoke-NativeSafe -FilePath "lms" -Arguments @("ps", "--json")
    try {
        if ($psRes.ExitCode -ne 0) { throw "lms ps failed" }
        # Assign first: PowerShell 5.1 emits a JSON array as a single pipeline object
        $parsed = ($psRes.Output | Where-Object { $_ -match '^\s*[\[\]{}"]' }) -join "`n" | ConvertFrom-Json
        $remIds = @($parsed | ForEach-Object { $_.identifier } | Where-Object { $_ })
        if ($remIds.Count -eq 0) {
            $flushed = $true
            Write-Host "  [OK] 0 models loaded in VRAM." -ForegroundColor Green
        } else {
            Write-Host ("  [WARN] Still loaded: {0}" -f ($remIds -join ", ")) -ForegroundColor Yellow
        }
    } catch {
        Write-Host "  [WARN] Could not confirm which models are still loaded." -ForegroundColor Yellow
    }
} else {
    Write-Host "[WARN] 'lms' CLI not found on PATH." -ForegroundColor Yellow
}

# Only stop the standalone coder server this stack uses, never other llama-server processes
if ($coderMode -ne "lmstudio") {
    $ownerIds = @(Get-NetTCPConnection -LocalPort $coderPort -State Listen -ErrorAction SilentlyContinue | Select-Object -ExpandProperty OwningProcess -Unique)
    foreach ($ownerId in $ownerIds) {
        $llamaProc = Get-Process -Id $ownerId -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -eq "llama-server" }
        if ($llamaProc) {
            Write-Host "[INFO] Stopping standalone llama-server on port $coderPort..." -ForegroundColor Yellow
            $llamaProc | Stop-Process -Force -ErrorAction SilentlyContinue
        }
    }
}

Write-Host ""
if ($flushed) {
    Write-Host "[DONE] GPU VRAM flushed." -ForegroundColor Green
} else {
    Write-Host "[WARN] Could not confirm that all models were unloaded. Check LM Studio." -ForegroundColor Yellow
    exit 1
}
