<#
.SYNOPSIS
    Optional per-project optimizer for heavy repositories.
    NOTE: Global AI rules (AGENTS.md / CLAUDE.md) and .ai/ gitignore ALREADY
    apply automatically to every project on this PC.
    This helper adds a pre-built REPO_MAP.md and t3.json (worktree .env copy +
    node_modules/.venv junction + Compact Diff / Update Repo Map commands) to a
    specific repository if desired.
#>
param(
    [string]$RepoPath = ""
)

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

function Write-Utf8NoBom {
    param([string]$Path, [string]$Content)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Content, $utf8NoBom)
}

function Select-FolderDialog {
    param([string]$Description = "Select a Git repository folder to optimize")
    try {
        Add-Type -AssemblyName System.Windows.Forms | Out-Null
        $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
        $dialog.Description = $Description
        $dialog.ShowNewFolderButton = $false
        $result = $dialog.ShowDialog()
        if ($result -eq [System.Windows.Forms.DialogResult]::OK) {
            return $dialog.SelectedPath
        }
    } catch {
        return ""
    }
    return ""
}

Write-Host ""
Write-Host "NOTE: Global AI rules (AGENTS.md, CLAUDE.md, OpenCode subagents) and .ai/" -ForegroundColor DarkCyan
Write-Host "      gitignore are ALREADY active globally across every project on this PC." -ForegroundColor DarkCyan
Write-Host "      This optional tool adds REPO_MAP.md + t3.json worktree helpers to a repo." -ForegroundColor DarkCyan

if ([string]::IsNullOrWhiteSpace($RepoPath)) {
    Write-Host ""
    $choice = Read-Host "Press [Enter] to pick a project folder, paste a path, or type SKIP"
    if ($choice -match "^(?i)skip$") {
        Write-Host "[INFO] Skipped optional repository optimization." -ForegroundColor Yellow
        exit 0
    } elseif ([string]::IsNullOrWhiteSpace($choice)) {
        $RepoPath = Select-FolderDialog
    } else {
        $RepoPath = $choice.Trim('"').Trim()
    }
}

if ([string]::IsNullOrWhiteSpace($RepoPath) -or -not (Test-Path $RepoPath)) {
    Write-Host "[WARN] No valid folder selected. Exiting." -ForegroundColor Yellow
    exit 1
}

$RepoPath = (Resolve-Path $RepoPath).Path
Write-Host "[INFO] Optimizing repository: $RepoPath" -ForegroundColor Cyan

# --- 1. REPO_MAP.md ---
$repoMapPath = Join-Path $RepoPath "REPO_MAP.md"
$trackedFiles = @()
$isGitRepo = Test-Path (Join-Path $RepoPath ".git")
if ($isGitRepo -and (Get-Command git -ErrorAction SilentlyContinue)) {
    Push-Location $RepoPath
    try {
        $gitRes = Invoke-NativeSafe -FilePath "git" -Arguments @("ls-files")
        if ($gitRes.ExitCode -eq 0 -and $gitRes.Output.Count -gt 0) {
            $trackedFiles = @($gitRes.Output | Select-Object -First 200)
        }
    } finally {
        Pop-Location
    }
}
if ($trackedFiles.Count -eq 0) {
    $trackedFiles = @(Get-ChildItem -Path $RepoPath -Recurse -File -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -notmatch "\\(\.git|node_modules|\.venv|venv|dist|build|__pycache__|\.ai)\\" } |
        Select-Object -First 200 |
        ForEach-Object { $_.FullName.Substring($RepoPath.Length).TrimStart('\', '/') -replace '\\', '/' })
}

$repoName = Split-Path -Leaf $RepoPath
$timestamp = Get-Date -Format "yyyy-MM-dd HH:mm"
$mapLines = New-Object System.Collections.Generic.List[string]
$mapLines.Add("# Repository Map: $repoName")
$mapLines.Add("")
$mapLines.Add("Generated: $timestamp (Top $($trackedFiles.Count) tracked/project files)")
$mapLines.Add("Read this file first before running broad directory scans.")
$mapLines.Add("")
$mapLines.Add("## Key Paths")
$mapLines.Add('```text')
foreach ($f in $trackedFiles) {
    $mapLines.Add($f)
}
$mapLines.Add('```')
Write-Utf8NoBom -Path $repoMapPath -Content ($mapLines -join "`r`n")
Write-Host "  [OK] Wrote REPO_MAP.md ($($trackedFiles.Count) entries)" -ForegroundColor Green

# --- 2. t3.json ---
$t3JsonPath = Join-Path $RepoPath "t3.json"
$stackHome = Join-Path $env:USERPROFILE "HybridAIStack"
$templateT3Candidates = @(
    (Join-Path $stackHome "rules-repo\templates\t3.json"),
    (Join-Path $stackHome "bundled-defaults\templates\t3.json")
)
$templateSrc = ($templateT3Candidates | Where-Object { Test-Path $_ } | Select-Object -First 1)

if ($templateSrc) {
    $t3JsonContent = Get-Content $templateSrc -Raw
} else {
    $t3Config = [ordered]@{
        worktree = [ordered]@{
            copyFiles = @(".env", ".env.local")
            onCreate  = 'powershell -NoProfile -Command "if (Test-Path ..\.env) { Copy-Item ..\.env .env -Force }; if ((Test-Path package.json) -and -not (Test-Path node_modules)) { if (Test-Path ..\node_modules) { cmd /c mklink /J node_modules ..\node_modules | Out-Null } }; if ((Test-Path pyproject.toml) -and -not (Test-Path .venv)) { if (Test-Path ..\.venv) { cmd /c mklink /J .venv ..\.venv | Out-Null } }"'
        }
        commands = @(
            [ordered]@{ name = "Compact Diff"; command = "git diff -U1 --stat && git diff -U1" },
            [ordered]@{ name = "Update Repo Map"; command = 'powershell -NoProfile -Command "$f = git ls-files | Select-Object -First 200; Set-Content -Path REPO_MAP.md -Value (@(''# Repository Map'', '''', ''---'') + $f) -Encoding UTF8"' }
        )
    }
    $t3JsonContent = $t3Config | ConvertTo-Json -Depth 6
}

if (Test-Path $t3JsonPath) {
    $backupT3 = "$t3JsonPath.bak.$(Get-Date -Format 'yyyyMMdd-HHmmss')"
    Copy-Item $t3JsonPath $backupT3 -Force
    Write-Host "  [INFO] Backed up existing t3.json -> $(Split-Path -Leaf $backupT3)" -ForegroundColor DarkGray
}
Write-Utf8NoBom -Path $t3JsonPath -Content $t3JsonContent
Write-Host "  [OK] Wrote t3.json (worktree .env copy, dependency junction, Compact Diff, Update Repo Map)" -ForegroundColor Green

Write-Host ""
Write-Host "[DONE] Repository optimized." -ForegroundColor Green
