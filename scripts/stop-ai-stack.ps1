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

Write-Host "============================================================" -ForegroundColor Cyan
Write-Host "  STOPPING HYBRIDAI STACK (FLUSHING ALL GPU VRAM)" -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan

if (-not (Get-Command lms -ErrorAction SilentlyContinue)) {
    $lmsCandidate = Join-Path $env:USERPROFILE ".lmstudio\bin"
    if (Test-Path $lmsCandidate) {
        $env:Path = "$lmsCandidate;$env:Path"
    }
}

if (Get-Command lms -ErrorAction SilentlyContinue) {
    Write-Host "[1/2] Unloading all models from LM Studio..." -ForegroundColor Yellow
    $uRes = Invoke-NativeSafe -FilePath "lms" -Arguments @("unload", "--all")
    foreach ($line in $uRes.Output) { Write-Host "  $line" -ForegroundColor Gray }
    Write-Host "[2/2] Remaining resident models:" -ForegroundColor Yellow
    $pRes = Invoke-NativeSafe -FilePath "lms" -Arguments @("ps")
    foreach ($line in $pRes.Output) { Write-Host "  $line" -ForegroundColor Gray }
} else {
    Write-Host "[WARN] 'lms' CLI not found on PATH." -ForegroundColor Yellow
}

$llamaProc = Get-Process -Name "llama-server" -ErrorAction SilentlyContinue
if ($llamaProc) {
    Write-Host "[INFO] Stopping standalone llama-server process..." -ForegroundColor Yellow
    $llamaProc | Stop-Process -Force -ErrorAction SilentlyContinue
}

Write-Host ""
Write-Host "[DONE] GPU VRAM flushed." -ForegroundColor Green
