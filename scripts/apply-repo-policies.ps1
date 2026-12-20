<#
.SYNOPSIS
    Optional per-project optimizer for heavy repositories.
    NOTE: Global AI rules (AGENTS.md / CLAUDE.md) and .ai/ gitignore ALREADY
    apply automatically to every project on this PC.
    This helper adds a pre-built REPO_MAP.md and t3.json (a worktree setup script that
    copies .env files and installs dependencies + Compact Diff / Update Repo Map) to a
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
    (Join-Path $stackHome "bundled-defaults\templates\t3.json"),
    (Join-Path (Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)) "templates\t3.json")
)

function Read-JsonFile {
    param([string]$Path)
    try { return ([System.IO.File]::ReadAllText($Path) | ConvertFrom-Json) } catch { return $null }
}

# Skip templates in the old worktree/commands format, which T3 Code ignores
$template = $null
foreach ($candidate in $templateT3Candidates) {
    if (Test-Path $candidate) {
        $parsed = Read-JsonFile $candidate
        if ($parsed -and $parsed.scripts) { $template = $parsed; break }
    }
}
if (-not $template) {
    Write-Host "  [FAIL] No usable t3.json template found. Re-run setup." -ForegroundColor Red
    exit 1
}

$result = $template
if (Test-Path $t3JsonPath) {
    $existing = Read-JsonFile $t3JsonPath
    if (-not $existing) {
        Write-Host "  [FAIL] The existing t3.json is not valid JSON, so it was left unchanged. Fix it and try again." -ForegroundColor Red
        exit 1
    }
    $backupT3 = "$t3JsonPath.bak.$(Get-Date -Format 'yyyyMMdd-HHmmss')"
    Copy-Item $t3JsonPath $backupT3 -Force
    Write-Host "  [INFO] Backed up existing t3.json -> $(Split-Path -Leaf $backupT3)" -ForegroundColor DarkGray

    # Keep the project's own settings and scripts; only add HybridAI scripts that are missing
    foreach ($oldKey in @("worktree", "commands")) { $existing.PSObject.Properties.Remove($oldKey) }
    $scripts = @($existing.scripts | Where-Object { $_ })
    $names = @($scripts | ForEach-Object { $_.name })
    $hasSetup = @($scripts | Where-Object { $_.runOnWorktreeCreate }).Count -gt 0
    foreach ($s in $template.scripts) {
        if ($names -contains $s.name) { continue }
        if ($s.runOnWorktreeCreate -and $hasSetup) { continue }
        $scripts += $s
    }
    $existing | Add-Member -NotePropertyName "scripts" -NotePropertyValue $scripts -Force
    $result = $existing
}
Write-Utf8NoBom -Path $t3JsonPath -Content ($result | ConvertTo-Json -Depth 10)
Write-Host "  [OK] Wrote t3.json (Setup Worktree, Compact Diff, Update Repo Map)" -ForegroundColor Green
Write-Host "  [INFO] Commit t3.json so new worktrees can use it." -ForegroundColor DarkGray

Write-Host ""
Write-Host "[DONE] Repository optimized." -ForegroundColor Green
