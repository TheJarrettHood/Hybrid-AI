<#
.SYNOPSIS
    Syncs global AI orchestration rules and OpenCode subagents from
    https://github.com/TheJarrettHood/Hybrid-AI (falling back cleanly to local bundled defaults when offline
    or before the repository is published).
    ONLY reads rules/ and agents/ so storing the installer in the same GitHub
    repo never affects or pollutes global policies.
#>
param(
    [string]$RepoUrl = "",
    [string]$CoderProviderRef = "",
    [switch]$Quiet
)

$ErrorActionPreference = "Stop"

function Write-SyncMsg {
    param([string]$Level, [string]$Text)
    if ($Quiet -and $Level -eq "INFO") { return }
    $color = switch ($Level) {
        "OK"   { "Green" }
        "WARN" { "Yellow" }
        "FAIL" { "Red" }
        default { "Gray" }
    }
    Write-Host ("[{0}] {1}" -f $Level, $Text) -ForegroundColor $color
}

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

$stackHome      = Join-Path $env:USERPROFILE "HybridAIStack"
$stateFile      = Join-Path $stackHome "stack-state.json"
$localCloneDir  = Join-Path $stackHome "rules-repo"
$bundledDir     = Join-Path $stackHome "bundled-defaults"
$scriptDir      = Split-Path -Parent $MyInvocation.MyCommand.Path
$installerRoot  = Split-Path -Parent $scriptDir

$defaultRepoUrl = "https://github.com/TheJarrettHood/Hybrid-AI.git"
$savedCoderMode = "lmstudio"
if (Test-Path $stateFile) {
    try {
        $st = Get-Content $stateFile -Raw | ConvertFrom-Json
        if ([string]::IsNullOrWhiteSpace($RepoUrl) -and $st.rulesRepoUrl) {
            $RepoUrl = $st.rulesRepoUrl
        }
        if ($st.coderMode) { $savedCoderMode = $st.coderMode }
    } catch { }
}
if ([string]::IsNullOrWhiteSpace($RepoUrl)) {
    $RepoUrl = $defaultRepoUrl
}
if ([string]::IsNullOrWhiteSpace($CoderProviderRef)) {
    $CoderProviderRef = if ($savedCoderMode -eq "lmstudio") { "lmstudio/local-coder" } else { "bonsai-standalone/local-coder" }
}

$sourceDir = ""
$syncSourceLabel = ""

# 1. Try syncing from GitHub (non-interactive, skips cleanly if offline or repo not yet published)
if (Get-Command git -ErrorAction SilentlyContinue) {
    $prevPrompt = $env:GIT_TERMINAL_PROMPT
    $env:GIT_TERMINAL_PROMPT = "0"
    try {
        if (Test-Path (Join-Path $localCloneDir ".git")) {
            Write-SyncMsg "INFO" "Checking for rule updates from $RepoUrl..."
            $pullRes = Invoke-NativeSafe -FilePath "git" -Arguments @("-C", $localCloneDir, "pull", "--ff-only", "--quiet")
            if ($pullRes.ExitCode -eq 0) {
                $sourceDir = $localCloneDir
                $syncSourceLabel = "GitHub ($RepoUrl)"
            } else {
                Write-SyncMsg "WARN" "Could not pull from GitHub (offline or branch diverged); using last cached copy."
                if (Test-Path (Join-Path $localCloneDir "rules\AGENTS.md")) {
                    $sourceDir = $localCloneDir
                    $syncSourceLabel = "Cached GitHub clone"
                }
            }
        } else {
            Write-SyncMsg "INFO" "Cloning global rules from $RepoUrl..."
            if (Test-Path $localCloneDir) {
                Remove-Item -Path $localCloneDir -Recurse -Force -ErrorAction SilentlyContinue
            }
            $cloneRes = Invoke-NativeSafe -FilePath "git" -Arguments @("clone", "--depth", "1", "--quiet", $RepoUrl, $localCloneDir)
            if ($cloneRes.ExitCode -eq 0 -and (Test-Path (Join-Path $localCloneDir "rules\AGENTS.md"))) {
                $sourceDir = $localCloneDir
                $syncSourceLabel = "GitHub ($RepoUrl)"
            } else {
                Write-SyncMsg "WARN" "GitHub repo not reachable yet (offline or not published yet). Using bundled local defaults."
                if (Test-Path $localCloneDir) {
                    Remove-Item -Path $localCloneDir -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
        }
    } finally {
        $env:GIT_TERMINAL_PROMPT = $prevPrompt
    }
}

# 2. Fallback to bundled defaults if GitHub wasn't available
if ([string]::IsNullOrWhiteSpace($sourceDir)) {
    if (Test-Path (Join-Path $bundledDir "rules\AGENTS.md")) {
        $sourceDir = $bundledDir
        $syncSourceLabel = "Bundled local defaults ($bundledDir)"
    } elseif (Test-Path (Join-Path $installerRoot "rules\AGENTS.md")) {
        $sourceDir = $installerRoot
        $syncSourceLabel = "Installer package defaults"
    } else {
        Write-SyncMsg "FAIL" "No rules source found (neither GitHub nor bundled defaults)."
        exit 1
    }
}

# 3. Deploy ONLY rules/ and agents/ to global directories (ignores installer/scripts/docs)
$rulesSrc  = Join-Path $sourceDir "rules"
$agentsSrc = Join-Path $sourceDir "agents"

$agentsRulePath = Join-Path $rulesSrc "AGENTS.md"
$claudeRulePath = Join-Path $rulesSrc "CLAUDE.md"

if (-not (Test-Path $agentsRulePath)) {
    Write-SyncMsg "FAIL" "Missing rules\AGENTS.md in $sourceDir"
    exit 1
}

$agentsContent = Get-Content $agentsRulePath -Raw
$claudeHeader  = if (Test-Path $claudeRulePath) { (Get-Content $claudeRulePath -Raw).TrimEnd() } else { "# Claude Code Global Orchestration Policy" }
$claudeFull    = $claudeHeader + "`r`n`r`n---`r`n`r`n" + $agentsContent

# 3a. Global Gemini rules (~/.gemini/AGENTS.md)
$geminiGlobalPath = Join-Path $env:USERPROFILE ".gemini\AGENTS.md"
Write-Utf8NoBom -Path $geminiGlobalPath -Content $agentsContent

# 3b. Global Claude rules (~/.claude/CLAUDE.md)
$claudeGlobalPath = Join-Path $env:USERPROFILE ".claude\CLAUDE.md"
Write-Utf8NoBom -Path $claudeGlobalPath -Content $claudeFull

# 3c. Global OpenCode rules (~/.config/opencode/AGENTS.md)
$ocGlobalRulesPath = Join-Path $env:USERPROFILE ".config\opencode\AGENTS.md"
Write-Utf8NoBom -Path $ocGlobalRulesPath -Content $agentsContent

# 3d. Global OpenCode 4 subagents (~/.config/opencode/agents/*.md)
$ocAgentsDir = Join-Path $env:USERPROFILE ".config\opencode\agents"
New-Item -ItemType Directory -Force -Path $ocAgentsDir | Out-Null

$agentCount = 0
if (Test-Path $agentsSrc) {
    $agentFiles = @(Get-ChildItem -Path $agentsSrc -Filter "*.md" -File)
    foreach ($af in $agentFiles) {
        $raw = Get-Content $af.FullName -Raw
        $rendered = $raw.Replace("__CODER_MODEL__", $CoderProviderRef)
        Write-Utf8NoBom -Path (Join-Path $ocAgentsDir $af.Name) -Content $rendered
        $agentCount++
    }
}

# 4. Ensure global Gitignore excludes .ai/ across ALL repositories
$globalIgnorePath = Join-Path $env:USERPROFILE ".gitignore_global"
if (Test-Path $globalIgnorePath) {
    $igText = Get-Content $globalIgnorePath -Raw -ErrorAction SilentlyContinue
    if ($igText -notmatch "(?m)^\s*\.ai/?\s*$") {
        $prefix = if ($igText -and -not $igText.EndsWith("`n")) { "`r`n" } else { "" }
        Write-Utf8NoBom -Path $globalIgnorePath -Content ($igText + $prefix + "`r`n# HybridAI session handoff notes`r`n.ai/`r`n")
    }
} else {
    Write-Utf8NoBom -Path $globalIgnorePath -Content "# HybridAI global gitignore`r`n.ai/`r`n"
}

if (Get-Command git -ErrorAction SilentlyContinue) {
    $null = Invoke-NativeSafe -FilePath "git" -Arguments @("config", "--global", "core.excludesfile", $globalIgnorePath)
}

$syncMeta = [ordered]@{
    lastSyncUtc = (Get-Date).ToUniversalTime().ToString("o")
    source      = $syncSourceLabel
    repoUrl     = $RepoUrl
    agentsCount = $agentCount
}
Write-Utf8NoBom -Path (Join-Path $stackHome "last-sync.json") -Content ($syncMeta | ConvertTo-Json -Depth 4)

Write-SyncMsg "OK" "Synced global policies (Gemini, Claude, OpenCode + $agentCount subagents) from: $syncSourceLabel"
