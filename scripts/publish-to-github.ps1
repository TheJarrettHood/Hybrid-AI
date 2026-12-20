<#
.SYNOPSIS
    One-click script to publish this HybridAI folder (global rules, subagents,
    templates, and installer) to public GitHub repo:
    https://github.com/TheJarrettHood/Hybrid-AI
#>
$ErrorActionPreference = "Stop"

function Invoke-NativeSafe {
    param([string]$FilePath, [string[]]$Arguments = @(), [switch]$StreamOutput)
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

function Refresh-SessionPath {
    $m = [System.Environment]::GetEnvironmentVariable("Path", "Machine")
    $u = [System.Environment]::GetEnvironmentVariable("Path", "User")
    $env:Path = "$m;$u"
}

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoDir   = Split-Path -Parent $scriptDir

Write-Host "============================================================================" -ForegroundColor Cyan
Write-Host "  PUBLISH TO GITHUB: TheJarrettHood/Hybrid-AI (PUBLIC)" -ForegroundColor Cyan
Write-Host "============================================================================" -ForegroundColor Cyan
Write-Host "  Source folder: $repoDir" -ForegroundColor Gray
Write-Host "  NOTE: GitHub converts spaces in repo names to hyphens ('Hybrid-AI')." -ForegroundColor DarkGray
Write-Host ""

if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    Write-Host "[FAIL] Git is not installed yet. Run CLICK_HERE_TO_INSTALL.bat first." -ForegroundColor Red
    exit 1
}

if (-not (Get-Command gh -ErrorAction SilentlyContinue)) {
    Write-Host "[INFO] Installing GitHub CLI (GitHub.cli) via WinGet..." -ForegroundColor Yellow
    $null = Start-Process -FilePath "winget" -ArgumentList @("install", "--id", "GitHub.cli", "--exact", "--accept-package-agreements", "--accept-source-agreements", "--silent") -Wait -NoNewWindow -PassThru
    Refresh-SessionPath
    if (-not (Get-Command gh -ErrorAction SilentlyContinue)) {
        Write-Host "[FAIL] Could not find 'gh' after install. Close and re-run Publish-To-GitHub.bat." -ForegroundColor Red
        exit 1
    }
}

$authCheck = Invoke-NativeSafe -FilePath "gh" -Arguments @("auth", "status")
if ($authCheck.ExitCode -ne 0) {
    Write-Host ""
    Write-Host ">>> ACTION NEEDED: SIGN INTO GITHUB (TheJarrettHood) <<<" -ForegroundColor Magenta
    Write-Host "A GitHub login prompt will start below (pick GitHub.com -> HTTPS -> Login with web browser)." -ForegroundColor Yellow
    $loginRes = Invoke-NativeSafe -FilePath "gh" -Arguments @("auth", "login", "--hostname", "github.com", "--git-protocol", "https", "--web") -StreamOutput
    if ($loginRes.ExitCode -ne 0) {
        Write-Host "[FAIL] GitHub authentication did not complete." -ForegroundColor Red
        exit 1
    }
} else {
    Write-Host "[OK]   Already signed into GitHub CLI." -ForegroundColor Green
}

$gName  = (Invoke-NativeSafe "git" @("config", "--global", "user.name")).Output | Select-Object -First 1
$gEmail = (Invoke-NativeSafe "git" @("config", "--global", "user.email")).Output | Select-Object -First 1
if ([string]::IsNullOrWhiteSpace($gName)) {
    $null = Invoke-NativeSafe "git" @("config", "--global", "user.name", "TheJarrettHood")
}
if ([string]::IsNullOrWhiteSpace($gEmail)) {
    $null = Invoke-NativeSafe "git" @("config", "--global", "user.email", "TheJarrettHood@users.noreply.github.com")
}

Push-Location $repoDir
try {
    if (-not (Test-Path (Join-Path $repoDir ".git"))) {
        Write-Host "[INFO] Initializing local Git repository..." -ForegroundColor Gray
        $null = Invoke-NativeSafe "git" @("init", "-b", "main")
    }

    $null = Invoke-NativeSafe "git" @("add", "-A")
    $statusRes = Invoke-NativeSafe "git" @("status", "--porcelain")
    if ($statusRes.Output.Count -gt 0) {
        Write-Host "[INFO] Committing HybridAI v0.4.0 files..." -ForegroundColor Gray
        $null = Invoke-NativeSafe "git" @("commit", "-m", "HybridAI v0.4.0: global rules, subagents, templates, and Windows installer") -StreamOutput
    } else {
        Write-Host "[OK]   Working tree already committed." -ForegroundColor Green
    }

    $viewRes = Invoke-NativeSafe -FilePath "gh" -Arguments @("repo", "view", "TheJarrettHood/Hybrid-AI")
    if ($viewRes.ExitCode -ne 0) {
        Write-Host "[INFO] Creating public GitHub repository TheJarrettHood/Hybrid-AI and pushing..." -ForegroundColor Yellow
        $createRes = Invoke-NativeSafe -FilePath "gh" -Arguments @("repo", "create", "TheJarrettHood/Hybrid-AI", "--public", "--source=.", "--remote=origin", "--push", "--description", "HybridAI: Automated 3-tier local + frontier coding stack installer and auto-synced global AI rules") -StreamOutput
        if ($createRes.ExitCode -ne 0) {
            Write-Host "[FAIL] Failed to create/push repo via gh." -ForegroundColor Red
            exit 1
        }
    } else {
        Write-Host "[INFO] Repository TheJarrettHood/Hybrid-AI already exists. Pushing latest changes..." -ForegroundColor Yellow
        $remRes = Invoke-NativeSafe "git" @("remote", "get-url", "origin")
        if ($remRes.ExitCode -ne 0) {
            $null = Invoke-NativeSafe "git" @("remote", "add", "origin", "https://github.com/TheJarrettHood/Hybrid-AI.git")
        }
        $pushRes = Invoke-NativeSafe "git" @("push", "-u", "origin", "main") -StreamOutput
        if ($pushRes.ExitCode -ne 0) {
            Write-Host "[WARN] Push returned exit code $($pushRes.ExitCode). Pull first if edits were made directly on GitHub." -ForegroundColor Yellow
            exit 1
        }
    }
} finally {
    Pop-Location
}

Write-Host ""
Write-Host "[DONE] Published successfully to: https://github.com/TheJarrettHood/Hybrid-AI" -ForegroundColor Green
Write-Host "       Any PC running HybridAI will now auto-sync rules/ and agents/ from this repo!" -ForegroundColor Green
