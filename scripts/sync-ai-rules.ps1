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
    [string]$SwarmProviderRef = "",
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

function Read-TextFile {
    param([string]$Path)
    # ReadAllText defaults to UTF-8; PowerShell 5.1's Get-Content would read it as ANSI
    if (Test-Path -LiteralPath $Path) { return [System.IO.File]::ReadAllText($Path) }
    return ""
}

function Backup-UserFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    New-Item -ItemType Directory -Force -Path $backupDir | Out-Null
    $folder = (Split-Path -Leaf (Split-Path -Parent $Path)).TrimStart('.')
    $dest = Join-Path $backupDir ("{0}-{1}.{2}.bak" -f $folder, (Split-Path -Leaf $Path), (Get-Date -Format "yyyyMMdd-HHmmss"))
    Copy-Item -LiteralPath $Path -Destination $dest -Force
    Write-SyncMsg "INFO" "Backed up your old $(Split-Path -Leaf $Path) to $dest"
}

# Updates only the HybridAI block inside a rules file. Everything else in it is the user's.
function Set-ManagedBlock {
    param([string]$Path, [string]$Content)
    $beginTag = "<!-- HYBRIDAI:BEGIN"
    $endTag   = "<!-- HYBRIDAI:END -->"
    $body     = ($Content.Trim() -replace "`r?`n", "`r`n")
    $block    = "$beginTag (auto-synced: edits inside this block are replaced, text outside it is kept) -->`r`n$body`r`n$endTag"

    $existing = Read-TextFile $Path
    $start = $existing.IndexOf($beginTag, [System.StringComparison]::Ordinal)
    $end   = $existing.IndexOf($endTag, [System.StringComparison]::Ordinal)
    # Versions up to the first v0.4.1 wrote the policy without markers and replaced the whole file
    $legacy = [regex]::Match($existing, '(?s)(# Claude Code Global Orchestration Policy.*?)?# Hybrid AI Orchestration & Quota Efficiency Policy.*?globally ignored by Git\.\)')

    if ($start -ge 0 -and $end -gt $start) {
        $new = $existing.Substring(0, $start) + $block + $existing.Substring($end + $endTag.Length)
    } elseif ($start -ge 0 -or $end -ge 0) {
        Write-SyncMsg "WARN" "Did not update ${Path}: its HYBRIDAI:BEGIN or HYBRIDAI:END line is missing. Delete the one that is left, then sync again."
        $script:skippedFiles++
        return
    } elseif ($legacy.Success) {
        $new = $existing.Substring(0, $legacy.Index) + $block + $existing.Substring($legacy.Index + $legacy.Length)
    } elseif ([string]::IsNullOrWhiteSpace($existing)) {
        $new = $block + "`r`n"
    } else {
        $new = $existing.TrimEnd() + "`r`n`r`n" + $block + "`r`n"
    }

    if ($new -cne $existing) {
        Backup-UserFile $Path
        Write-Utf8NoBom -Path $Path -Content $new
    }
}

$skippedFiles   = 0
$stackHome      = Join-Path $env:USERPROFILE "HybridAIStack"
$stateFile      = Join-Path $stackHome "stack-state.json"
$backupDir      = Join-Path $stackHome "backups"
$localCloneDir  = Join-Path $stackHome "rules-repo"
$bundledDir     = Join-Path $stackHome "bundled-defaults"
$scriptDir      = Split-Path -Parent $MyInvocation.MyCommand.Path
$installerRoot  = Split-Path -Parent $scriptDir

$defaultRepoUrl = "https://github.com/TheJarrettHood/Hybrid-AI.git"
$savedSwarmKey  = "qwen3.5-4b"
if (Test-Path $stateFile) {
    try {
        $st = Get-Content $stateFile -Raw | ConvertFrom-Json
        if ([string]::IsNullOrWhiteSpace($RepoUrl) -and $st.rulesRepoUrl) {
            $RepoUrl = $st.rulesRepoUrl
        }
        if ($st.swarmModelKey) { $savedSwarmKey = $st.swarmModelKey }
    } catch { }
}
if ([string]::IsNullOrWhiteSpace($RepoUrl)) {
    $RepoUrl = $defaultRepoUrl
}
if ([string]::IsNullOrWhiteSpace($SwarmProviderRef)) {
    $SwarmProviderRef = "lmstudio/$savedSwarmKey"
}

$sourceDir = ""
$syncSourceLabel = ""

# 1. Try syncing from GitHub (non-interactive, skips cleanly if offline or repo not yet published)
if (Get-Command git -ErrorAction SilentlyContinue) {
    $prevPrompt = $env:GIT_TERMINAL_PROMPT
    $env:GIT_TERMINAL_PROMPT = "0"
    try {
        if (Test-Path (Join-Path $localCloneDir ".git")) {
            Write-SyncMsg "INFO" "Checking for newer rules at $RepoUrl..."
            $pullRes = Invoke-NativeSafe -FilePath "git" -Arguments @("-C", $localCloneDir, "pull", "--ff-only", "--quiet")
            if ($pullRes.ExitCode -eq 0) {
                $sourceDir = $localCloneDir
                $syncSourceLabel = "GitHub ($RepoUrl)"
            } else {
                Write-SyncMsg "WARN" "Could not get newer rules from GitHub. Using the copy downloaded last time."
                if (Test-Path (Join-Path $localCloneDir "rules\AGENTS.md")) {
                    $sourceDir = $localCloneDir
                    $syncSourceLabel = "the last GitHub download"
                }
            }
        } else {
            Write-SyncMsg "INFO" "Downloading the rules from $RepoUrl..."
            if (Test-Path $localCloneDir) {
                Remove-Item -Path $localCloneDir -Recurse -Force -ErrorAction SilentlyContinue
            }
            $cloneRes = Invoke-NativeSafe -FilePath "git" -Arguments @("clone", "--depth", "1", "--quiet", $RepoUrl, $localCloneDir)
            if ($cloneRes.ExitCode -eq 0 -and (Test-Path (Join-Path $localCloneDir "rules\AGENTS.md"))) {
                $sourceDir = $localCloneDir
                $syncSourceLabel = "GitHub ($RepoUrl)"
            } else {
                Write-SyncMsg "WARN" "Could not reach GitHub. Using the rules that came with the installer."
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
        $syncSourceLabel = "the copy that came with the installer"
    } elseif (Test-Path (Join-Path $installerRoot "rules\AGENTS.md")) {
        $sourceDir = $installerRoot
        $syncSourceLabel = "the installer folder"
    } else {
        Write-SyncMsg "FAIL" "No rules found, online or on this PC. Run setup again."
        exit 1
    }
}

# 3. Deploy ONLY rules/ and agents/ to global directories (ignores installer/scripts/docs)
$rulesSrc  = Join-Path $sourceDir "rules"
$agentsSrc = Join-Path $sourceDir "agents"

$agentsRulePath = Join-Path $rulesSrc "AGENTS.md"
$claudeRulePath = Join-Path $rulesSrc "CLAUDE.md"

if (-not (Test-Path $agentsRulePath)) {
    Write-SyncMsg "FAIL" "The file rules\AGENTS.md is missing from $sourceDir"
    exit 1
}

$agentsContent = Read-TextFile $agentsRulePath
$claudeHeader  = if (Test-Path $claudeRulePath) { (Read-TextFile $claudeRulePath).TrimEnd() } else { "# Claude Code Global Orchestration Policy" }
$claudeFull    = $claudeHeader + "`r`n`r`n---`r`n`r`n" + $agentsContent

# 3a. Global Gemini rules (~/.gemini/AGENTS.md)
$geminiGlobalPath = Join-Path $env:USERPROFILE ".gemini\AGENTS.md"
Set-ManagedBlock -Path $geminiGlobalPath -Content $agentsContent

# 3b. Global Claude rules (~/.claude/CLAUDE.md)
$claudeGlobalPath = Join-Path $env:USERPROFILE ".claude\CLAUDE.md"
Set-ManagedBlock -Path $claudeGlobalPath -Content $claudeFull

# 3c. Global OpenCode rules (~/.config/opencode/AGENTS.md)
#     The local models get short worker rules. The overseer policy would fill their small
#     context and tell them to delegate. Older rule sources have no WORKER.md.
$ocGlobalRulesPath = Join-Path $env:USERPROFILE ".config\opencode\AGENTS.md"
$workerRulePath = @($sourceDir, $bundledDir, $installerRoot) |
    ForEach-Object { Join-Path $_ "rules\WORKER.md" } |
    Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if ($workerRulePath) {
    Set-ManagedBlock -Path $ocGlobalRulesPath -Content (Read-TextFile $workerRulePath)
} else {
    Write-SyncMsg "WARN" "No rules\WORKER.md found; left $ocGlobalRulesPath unchanged."
    $skippedFiles++
}

# 3d. Global OpenCode local scout helpers (~/.config/opencode/agents/*.md)
$ocAgentsDir = Join-Path $env:USERPROFILE ".config\opencode\agents"
New-Item -ItemType Directory -Force -Path $ocAgentsDir | Out-Null

# Remove retired helper agents if left over from an older version
foreach ($retired in @("local-coder.md", "diff-reviewer.md")) {
    $retiredPath = Join-Path $ocAgentsDir $retired
    if (Test-Path -LiteralPath $retiredPath) {
        Backup-UserFile $retiredPath
        Remove-Item -LiteralPath $retiredPath -Force
    }
}

$agentCount = 0
if (Test-Path $agentsSrc) {
    $agentFiles = @(Get-ChildItem -Path $agentsSrc -Filter "*.md" -File)
    foreach ($af in $agentFiles) {
        $rendered = (Read-TextFile $af.FullName).Replace("__SWARM_MODEL__", $SwarmProviderRef)
        $agentDest = Join-Path $ocAgentsDir $af.Name
        if ((Read-TextFile $agentDest) -cne $rendered) {
            Backup-UserFile $agentDest
            Write-Utf8NoBom -Path $agentDest -Content $rendered
        }
        $agentCount++
    }
}

# 4. Ensure global Gitignore excludes .ai/ across ALL repositories.
#    Reuse the user's own global ignore file when there is one.
$hasGit = [bool](Get-Command git -ErrorAction SilentlyContinue)
$globalIgnorePath = ""
$setExcludesFile = $false
if ($hasGit) {
    $globalIgnorePath = [string]((Invoke-NativeSafe -FilePath "git" -Arguments @("config", "--global", "--path", "core.excludesfile")).Output | Select-Object -First 1)
}
if ([string]::IsNullOrWhiteSpace($globalIgnorePath)) {
    # Git reads this file by default, but only while core.excludesfile is unset
    $configHome = if ($env:XDG_CONFIG_HOME) { $env:XDG_CONFIG_HOME } else { Join-Path $env:USERPROFILE ".config" }
    $globalIgnorePath = Join-Path $configHome "git\ignore"
    if (-not (Test-Path -LiteralPath $globalIgnorePath)) {
        $globalIgnorePath = Join-Path $env:USERPROFILE ".gitignore_global"
        $setExcludesFile = $true
    }
}

$igText = Read-TextFile $globalIgnorePath
if ($igText -notmatch "(?m)^\s*\.ai/?\s*$") {
    Backup-UserFile $globalIgnorePath
    $prefix = if ($igText.Trim()) { $igText.TrimEnd() + "`r`n`r`n" } else { "" }
    Write-Utf8NoBom -Path $globalIgnorePath -Content ($prefix + "# HybridAI session handoff notes`r`n.ai/`r`n")
}
if ($hasGit -and $setExcludesFile) {
    $null = Invoke-NativeSafe -FilePath "git" -Arguments @("config", "--global", "core.excludesfile", $globalIgnorePath)
}

$syncMeta = [ordered]@{
    lastSyncUtc = (Get-Date).ToUniversalTime().ToString("o")
    source      = $syncSourceLabel
    repoUrl     = $RepoUrl
    agentsCount = $agentCount
}
Write-Utf8NoBom -Path (Join-Path $stackHome "last-sync.json") -Content ($syncMeta | ConvertTo-Json -Depth 4)

if ($skippedFiles -gt 0) {
    Write-SyncMsg "WARN" "Rules updated from $syncSourceLabel, but $skippedFiles could not be updated (see above)."
    exit 1
}
Write-SyncMsg "OK" "Rules are up to date for Gemini, Claude, OpenCode and $agentCount local scout helpers. Source: $syncSourceLabel"
