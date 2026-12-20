<#
.SYNOPSIS
    One-click script to publish this HybridAI folder (global rules, subagents,
    templates, and installer) to public GitHub repo:
    https://github.com/TheJarrettHood/Hybrid-AI
#>
$ErrorActionPreference = "Stop"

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
    # Called directly: capturing the output would hide the login prompts
    & gh auth login --hostname github.com --git-protocol https --web
    if ($LASTEXITCODE -ne 0) {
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
    $repoUrl = "https://github.com/TheJarrettHood/Hybrid-AI.git"
    $repoExists = (Invoke-NativeSafe -FilePath "gh" -Arguments @("repo", "view", "TheJarrettHood/Hybrid-AI")).ExitCode -eq 0

    if (-not (Test-Path (Join-Path $repoDir ".git"))) {
        Write-Host "[INFO] Initializing local Git repository..." -ForegroundColor Gray
        $null = Invoke-NativeSafe "git" @("init", "-b", "main")
        if ($repoExists) {
            # A freshly extracted folder has no history. Start from GitHub's, or the push is rejected.
            $null = Invoke-NativeSafe "git" @("remote", "add", "origin", $repoUrl)
            $fetchRes = Invoke-NativeSafe "git" @("fetch", "--quiet", "origin", "main")
            $resetRes = Invoke-NativeSafe "git" @("reset", "--mixed", "--quiet", "origin/main")
            if ($fetchRes.ExitCode -ne 0 -or $resetRes.ExitCode -ne 0) {
                Remove-Item -LiteralPath (Join-Path $repoDir ".git") -Recurse -Force
                Write-Host "[FAIL] Could not read the existing GitHub history. Check your connection and re-run." -ForegroundColor Red
                exit 1
            }
        }
    }

    $null = Invoke-NativeSafe "git" @("add", "-A")
    $statusRes = Invoke-NativeSafe "git" @("-c", "core.safecrlf=false", "status", "--short")
    if ($statusRes.Output.Count -gt 0) {
        Write-Host "Changes to publish (M = changed, A = added, D = deleted from GitHub):" -ForegroundColor Yellow
        foreach ($l in $statusRes.Output) { Write-Host "  $l" }
        $ok = Read-Host "Publish these changes? This replaces GitHub's version of these files (y/N)"
        if ($ok -notmatch "^(?i)y") {
            Write-Host "[INFO] Nothing was published." -ForegroundColor Yellow
            exit 1
        }
        $commitRes = Invoke-NativeSafe "git" @("commit", "--quiet", "-m", "HybridAI v0.4.1: global rules, subagents, templates, and Windows installer")
        if ($commitRes.ExitCode -ne 0) {
            Write-Host "[FAIL] Commit failed:" -ForegroundColor Red
            foreach ($l in $commitRes.Output) { Write-Host "  $l" }
            exit 1
        }
    } else {
        Write-Host "[OK]   Working tree already committed." -ForegroundColor Green
    }

    if (-not $repoExists) {
        Write-Host "[INFO] Creating public GitHub repository TheJarrettHood/Hybrid-AI and pushing..." -ForegroundColor Yellow
        $createRes = Invoke-NativeSafe -FilePath "gh" -Arguments @("repo", "create", "TheJarrettHood/Hybrid-AI", "--public", "--source=.", "--remote=origin", "--push", "--description", "HybridAI: Automated 2-tier local scouts + frontier coding stack installer and auto-synced global AI rules")
        if ($createRes.ExitCode -ne 0) {
            Write-Host "[FAIL] Failed to create/push repo via gh:" -ForegroundColor Red
            foreach ($l in $createRes.Output) { Write-Host "  $l" }
            exit 1
        }
    } else {
        Write-Host "[INFO] Pushing to existing repository TheJarrettHood/Hybrid-AI..." -ForegroundColor Yellow
        $remRes = Invoke-NativeSafe "git" @("remote", "get-url", "origin")
        if ($remRes.ExitCode -ne 0) {
            $null = Invoke-NativeSafe "git" @("remote", "add", "origin", $repoUrl)
        }
        # Use the gh sign-in from above. Git's own helper would open a second sign-in window.
        $pushRes = Invoke-NativeSafe "git" @("-c", "credential.helper=", "-c", "credential.helper=!gh auth git-credential", "push", "-u", "origin", "main")
        if ($pushRes.ExitCode -ne 0) {
            Write-Host "[FAIL] Push failed. If GitHub has newer edits, run 'git pull' in this folder first." -ForegroundColor Red
            foreach ($l in $pushRes.Output) { Write-Host "  $l" }
            exit 1
        }
    }
} finally {
    Pop-Location
}

Write-Host ""
Write-Host "[DONE] Published successfully to: https://github.com/TheJarrettHood/Hybrid-AI" -ForegroundColor Green
Write-Host "       Any PC running HybridAI will now auto-sync rules/ and agents/ from this repo!" -ForegroundColor Green
