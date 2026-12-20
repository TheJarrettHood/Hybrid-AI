<#
.SYNOPSIS
    Health check for HybridAI (2-tier Scouts + Main AI):
    CLI versions, 64-bit GPU VRAM + Shared spillover check, LM Studio server,
    Qwen3.5 4B scout model & context, Global AI policies (Gemini/Claude/OpenCode/
    Global Gitignore), and optional -LivePing (parallel scout responsiveness check).
#>
param(
    [switch]$LivePing,
    [switch]$RunClaudeDoctor
)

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

function Convert-RegMemoryToBytes {
    param($Value)
    if ($null -eq $Value) { return [uint64]0 }
    if ($Value -is [byte[]]) {
        if ($Value.Length -ge 8) { return [System.BitConverter]::ToUInt64($Value, 0) }
        if ($Value.Length -ge 4) { return [uint64][System.BitConverter]::ToUInt32($Value, 0) }
        return [uint64]0
    }
    try {
        $num = [double]$Value
        if ($num -gt 0) { return [uint64]$num }
    } catch { }
    return [uint64]0
}

function Get-AccurateGpuInventory {
    $regAdapters = @()
    $regPath = "HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}"
    if (Test-Path $regPath) {
        $subKeys = Get-ChildItem -Path $regPath -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -match "^\d{4}$" }
        foreach ($sk in $subKeys) {
            try {
                $props = Get-ItemProperty -Path $sk.PSPath -ErrorAction Stop
                $desc  = $props.DriverDesc
                if ([string]::IsNullOrWhiteSpace($desc)) { continue }
                $bytes = Convert-RegMemoryToBytes $props.'HardwareInformation.qwMemorySize'
                if ($bytes -eq 0) {
                    $bytes = Convert-RegMemoryToBytes $props.'HardwareInformation.MemorySize'
                }
                $regAdapters += [PSCustomObject]@{
                    DriverDesc       = $desc
                    MatchingDeviceId = if ($props.MatchingDeviceId) { $props.MatchingDeviceId.ToUpper() } else { "" }
                    VramBytes        = $bytes
                }
            } catch { }
        }
    }

    $nvidiaMap = @{}
    if (Get-Command nvidia-smi -ErrorAction SilentlyContinue) {
        $nvRes = Invoke-NativeSafe -FilePath "nvidia-smi" -Arguments @("--query-gpu=name,memory.total", "--format=csv,noheader,nounits")
        if ($nvRes.ExitCode -eq 0) {
            foreach ($line in $nvRes.Output) {
                $parts = $line -split ","
                if ($parts.Count -ge 2) {
                    $nName = $parts[0].Trim()
                    $mib = 0
                    if ([double]::TryParse($parts[1].Trim(), [ref]$mib)) {
                        $nvidiaMap[$nName.ToLower()] = [uint64]($mib * 1MB)
                    }
                }
            }
        }
    }

    $results = @()
    $wmiGpus = @(Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue)
    foreach ($g in $wmiGpus) {
        $name = if ($g.Name) { $g.Name.Trim() } else { "Unknown GPU" }
        if ($name -match "Microsoft Basic Display|Parsec|Virtual Desktop|Meta Virtual|Oculus|Citrix|IddSample|Remote Display") {
            continue
        }
        $pnpUpper = if ($g.PNPDeviceID) { $g.PNPDeviceID.ToUpper() } else { "" }
        $bytes = [uint64]0

        $matchedReg = @($regAdapters | Where-Object { $_.MatchingDeviceId -and $pnpUpper -and $pnpUpper.StartsWith($_.MatchingDeviceId) })
        if ($matchedReg.Count -eq 0) {
            $matchedReg = @($regAdapters | Where-Object { $_.DriverDesc -eq $name })
        }
        if ($matchedReg.Count -gt 0) {
            $bytes = ($matchedReg | Measure-Object -Property VramBytes -Maximum).Maximum
        }

        foreach ($nk in $nvidiaMap.Keys) {
            if ($name.ToLower() -like "*$nk*" -or $nk -like "*$($name.ToLower())*") {
                if ($nvidiaMap[$nk] -gt $bytes) { $bytes = $nvidiaMap[$nk] }
            }
        }

        if ($bytes -eq 0 -and $g.AdapterRAM) {
            $bytes = [uint64]$g.AdapterRAM
        }

        $vramGB = [math]::Round(($bytes / 1GB), 2)
        $results += [PSCustomObject]@{
            Name          = $name
            DriverVersion = $g.DriverVersion
            VramGB        = $vramGB
        }
    }
    return $results
}

$lmsCandidate = Join-Path $env:USERPROFILE ".lmstudio\bin"
if ((Test-Path $lmsCandidate) -and ($env:Path -notlike "*$lmsCandidate*")) {
    $env:Path = "$lmsCandidate;$env:Path"
}

$stackHome     = Join-Path $env:USERPROFILE "HybridAIStack"
$stateFile     = Join-Path $stackHome "stack-state.json"
$lmPort        = 1234
$swarmKey      = "qwen3.5-4b"
$swarmCtx      = 262144
$swarmParallel = 4
$overseer      = "Gemini"
if (Test-Path $stateFile) {
    try {
        $st = Get-Content $stateFile -Raw | ConvertFrom-Json
        if ($st.lmStudioPort)  { $lmPort = [int]$st.lmStudioPort }
        if ($st.swarmModelKey) { $swarmKey = $st.swarmModelKey }
        if ($st.swarmCtx)      { $swarmCtx = [int]$st.swarmCtx }
        if ($st.swarmParallel) { $swarmParallel = [int]$st.swarmParallel }
        if ($st.overseer)      { $overseer = $st.overseer }
    } catch { }
}

$opencodeBin = "opencode"
$ocCmdObj = Get-Command opencode.cmd -ErrorAction SilentlyContinue
if ($ocCmdObj) { $opencodeBin = $ocCmdObj.Source }

$passCount = 0
$warnCount = 0
$failCount = 0

function Report-Check {
    param([string]$Status, [string]$Label, [string]$Detail)
    switch ($Status) {
        "OK"   { $script:passCount++; Write-Host ("[OK]   {0,-28} {1}" -f $Label, $Detail) -ForegroundColor Green }
        "WARN" { $script:warnCount++; Write-Host ("[WARN] {0,-28} {1}" -f $Label, $Detail) -ForegroundColor Yellow }
        "FAIL" { $script:failCount++; Write-Host ("[FAIL] {0,-28} {1}" -f $Label, $Detail) -ForegroundColor Red }
    }
}

Write-Host "============================================================" -ForegroundColor Cyan
Write-Host "  HYBRIDAI HEALTH CHECK (SCOUT STACK)" -ForegroundColor Cyan
Write-Host "  OK = fine   WARN = worth a look   FAIL = needs fixing" -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan

$bionicProc = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
    $_.ProcessName -match "bionic" -or $_.MainWindowTitle -match "LM Studio Bionic"
})
if ($bionicProc.Count -gt 0) {
    Report-Check "WARN" "LM Studio Bionic is open" "That is fine, but change settings in the regular LM Studio app."
}

$cliList = @(
    @{ Name = "git";      Cmd = "git";        Flag = "--version" },
    @{ Name = "node";     Cmd = "node";       Flag = "-v" },
    @{ Name = "lms";      Cmd = "lms";        Flag = "--version" },
    @{ Name = "opencode"; Cmd = $opencodeBin; Flag = "--version" }
)
if ($overseer -eq "Claude") {
    $cliList += @{ Name = "claude"; Cmd = "claude"; Flag = "--version" }
}

foreach ($tool in $cliList) {
    if (Get-Command $tool.Cmd -ErrorAction SilentlyContinue) {
        $res = Invoke-NativeSafe -FilePath $tool.Cmd -Arguments @($tool.Flag)
        $ver = if ($res.Output.Count -gt 0) { $res.Output[0] } else { "installed" }
        Report-Check "OK" ("App: " + $tool.Name) "$ver"
    } else {
        $sev = if ($tool.Name -eq "claude") { "WARN" } else { "FAIL" }
        Report-Check $sev ("App: " + $tool.Name) "Not installed, or Windows cannot find it"
    }
}

if ($RunClaudeDoctor -and (Get-Command claude -ErrorAction SilentlyContinue)) {
    Write-Host ""
    Write-Host "--- Claude Doctor ---" -ForegroundColor Cyan
    $cdRes = Invoke-NativeSafe -FilePath "claude" -Arguments @("doctor")
    foreach ($l in $cdRes.Output) { Write-Host "  $l" -ForegroundColor Gray }
}

Write-Host ""
Write-Host "--- Graphics memory ---" -ForegroundColor Cyan
$gpus = @(Get-AccurateGpuInventory)
$qualifying = @($gpus | Where-Object { $_.VramGB -ge 7.5 })
$hasIGpu    = @($gpus | Where-Object { $_.VramGB -lt 6.0 -and $_.Name -match "Intel|Radeon\(TM\) Graphics|UHD|Iris" }).Count -gt 0

foreach ($g in $gpus) {
    Report-Check "OK" "Graphics card" "$($g.Name), $($g.VramGB) GB (driver $($g.DriverVersion))"
}
if ($qualifying.Count -eq 0) {
    Report-Check "FAIL" "Graphics card size" "No card with 8 GB+ of memory was found for Qwen3.5 4B."
}
if ($qualifying.Count -gt 0 -and $hasIGpu) {
    Report-Check "WARN" "Two graphics chips" "In LM Studio's Hardware settings, make sure only $($qualifying[0].Name) is on."
}

try {
    $dedSamples = (Get-Counter '\GPU Adapter Memory(*)\Dedicated Usage' -ErrorAction Stop).CounterSamples
    $shrSamples = (Get-Counter '\GPU Adapter Memory(*)\Shared Usage' -ErrorAction Stop).CounterSamples
    $maxDedGB = [math]::Round((($dedSamples | Measure-Object -Property CookedValue -Maximum).Maximum / 1GB), 2)
    $maxShrGB = [math]::Round((($shrSamples | Measure-Object -Property CookedValue -Maximum).Maximum / 1GB), 2)
    if ($maxDedGB -gt 14.5) {
        Report-Check "WARN" "Graphics memory used" "$maxDedGB GB. Nearly full: close heavy apps to avoid slowdowns."
    } else {
        Report-Check "OK" "Graphics memory used" "$maxDedGB GB"
    }
    if ($maxShrGB -gt 1.5) {
        Report-Check "WARN" "Slower shared memory" "$maxShrGB GB. Graphics memory is full, so scouts run slowly. Close heavy apps, then choose Stop and Start."
    } else {
        Report-Check "OK" "Slower shared memory" "$maxShrGB GB (a little is normal)"
    }
} catch {
    Report-Check "WARN" "Graphics memory used" "Windows did not report it. Look in Task Manager, Performance, GPU."
}

Write-Host ""
Write-Host "--- Local scout model ---" -ForegroundColor Cyan
$modelsInfo = @()
$modelIds = @()
$serverOk = $false
try {
    $mResp = Invoke-RestMethod -Uri "http://127.0.0.1:$lmPort/api/v0/models" -TimeoutSec 5
    $modelsInfo = @($mResp.data)
    $modelIds = @($modelsInfo | ForEach-Object { $_.id })
    $serverOk = $true
    Report-Check "OK" "LM Studio server" "Running (port $lmPort)"
} catch {
    try {
        $modelsResp = Invoke-RestMethod -Uri "http://127.0.0.1:$lmPort/v1/models" -TimeoutSec 5
        $modelsInfo = @($modelsResp.data)
        $modelIds = @($modelsInfo | ForEach-Object { $_.id })
        $serverOk = $true
        Report-Check "OK" "LM Studio server" "Running (port $lmPort)"
    } catch {
        Report-Check "FAIL" "LM Studio server" "Not running. Choose [1] Start AI Stack in the Control Panel."
    }
}

if ($serverOk) {
    if ($modelIds -contains $swarmKey) {
        Report-Check "OK" "Scout model ($swarmKey)" "Available"
    } else {
        Report-Check "FAIL" "Scout model ($swarmKey)" "Not found in LM Studio."
    }
    $scoutInfo = $modelsInfo | Where-Object { $_.id -eq $swarmKey } | Select-Object -First 1
    if ($scoutInfo -and $scoutInfo.state -eq "loaded") {
        $actualCtx = if ($scoutInfo.loaded_context_length) { [int]$scoutInfo.loaded_context_length } else { 0 }
        if ($swarmCtx -gt 0 -and $actualCtx -gt 0 -and $actualCtx -lt $swarmCtx) {
            Report-Check "WARN" "Scout context loaded" "$actualCtx (expected $swarmCtx; check BOM-free .gguf.json)."
        } else {
            Report-Check "OK" "Scout context loaded" "ctx=$actualCtx (parallel=$swarmParallel)"
        }
    } else {
        Report-Check "OK" "Scout slot status" "Idle (auto-loads on first scout request)"
    }
}

Write-Host ""
Write-Host "--- AI rules and OpenCode ---" -ForegroundColor Cyan
$policyChecks = @(
    @{ Label = "Rules for Gemini";   Path = (Join-Path $env:USERPROFILE ".gemini\AGENTS.md") },
    @{ Label = "Rules for Claude";   Path = (Join-Path $env:USERPROFILE ".claude\CLAUDE.md") },
    @{ Label = "Rules for OpenCode"; Path = (Join-Path $env:USERPROFILE ".config\opencode\AGENTS.md") },
    @{ Label = "OpenCode settings";  Path = (Join-Path $env:USERPROFILE ".config\opencode\opencode.jsonc") }
)
foreach ($pc in $policyChecks) {
    if (Test-Path $pc.Path) {
        Report-Check "OK" $pc.Label $pc.Path
    } else {
        Report-Check "FAIL" $pc.Label "Missing: $($pc.Path). Run setup again."
    }
}

$ignored = Invoke-NativeSafe -FilePath "git" -Arguments @("config", "--global", "--path", "core.excludesfile")
$ignorePath = [string]($ignored.Output | Select-Object -First 1)
if ([string]::IsNullOrWhiteSpace($ignorePath)) {
    $configHome = if ($env:XDG_CONFIG_HOME) { $env:XDG_CONFIG_HOME } else { Join-Path $env:USERPROFILE ".config" }
    $ignorePath = Join-Path $configHome "git\ignore"
}
if ((Test-Path $ignorePath) -and ((Get-Content $ignorePath -Raw) -match "(?m)^\s*\.ai/?\s*$")) {
    Report-Check "OK" "Git ignores .ai folders" $ignorePath
} else {
    Report-Check "FAIL" "Git ignores .ai folders" "Not set in $ignorePath. Choose [5] Sync AI Rules in the Control Panel."
}

$ocRoot = Join-Path $env:USERPROFILE ".config\opencode"
foreach ($agentFile in @("swarm-scout.md", "test-triage.md")) {
    $p = Join-Path $ocRoot "agents\$agentFile"
    if (Test-Path $p) {
        Report-Check "OK" "Helper: $($agentFile -replace '\.md$', '')" "Installed"
    } else {
        Report-Check "FAIL" "Helper: $($agentFile -replace '\.md$', '')" "Missing. Choose [5] Sync AI Rules in the Control Panel."
    }
}

$lastSyncFile = Join-Path $stackHome "last-sync.json"
if (Test-Path $lastSyncFile) {
    try {
        $sm = Get-Content $lastSyncFile -Raw | ConvertFrom-Json
        Report-Check "OK" "Rules last updated" "$($sm.lastSyncUtc) from $($sm.source)"
    } catch { }
}

$ocConfigPath = Join-Path $env:USERPROFILE ".config\opencode\opencode.jsonc"
if (Test-Path -LiteralPath $ocConfigPath) {
    try {
        $ocRaw = [System.IO.File]::ReadAllText($ocConfigPath)
        $ocCfg = $ocRaw | ConvertFrom-Json
        $hasT3Deny = @($ocCfg.policies | Where-Object { $_.action -eq "mcp.use" -and $_.resource -eq "t3-code-*" -and $_.effect -eq "deny" }).Count -gt 0
        if ($hasT3Deny) {
            Report-Check "OK" "OpenCode policies" "t3-code-* MCP tools stripped"
        } else {
            Report-Check "WARN" "OpenCode policies" "Missing mcp.use t3-code-* deny rule; starting prompt will be bloated."
        }
        if ($ocCfg.compaction -and $ocCfg.compaction.auto -eq $false) {
            Report-Check "OK" "OpenCode compaction" "auto=false (prevents compaction loops)"
        } else {
            Report-Check "WARN" "OpenCode compaction" "auto is not false; sessions may loop on compaction."
        }
        if ($ocCfg.agents -and $ocCfg.agents.build -and $ocCfg.agents.build.steps) {
            Report-Check "OK" "OpenCode build steps" "steps=$($ocCfg.agents.build.steps)"
        } else {
            Report-Check "WARN" "OpenCode build steps" "agents.build.steps is not set."
        }
        if ($ocRaw -match "local-coder|ternary-bonsai") {
            Report-Check "WARN" "Retired coder entries" "opencode.jsonc still references local-coder or ternary-bonsai."
        } else {
            Report-Check "OK" "OpenCode config clean" "Scout-only (no local-coder entries)"
        }
    } catch {
        Report-Check "WARN" "OpenCode settings parse" "Could not parse $ocConfigPath"
    }
}

$swarmRef = "lmstudio/$swarmKey"
if (Get-Command $opencodeBin -ErrorAction SilentlyContinue) {
    $ocRes = Invoke-NativeSafe -FilePath $opencodeBin -Arguments @("models")
    $ocModels = @($ocRes.Output | ForEach-Object { $_.Trim() })
    if ($ocModels -contains $swarmRef) {
        Report-Check "OK" "OpenCode can use" $swarmRef
    } else {
        Report-Check "FAIL" "OpenCode can use" "$swarmRef is missing, so scouts cannot be used. Run setup again."
    }
}

if ($LivePing) {
    Write-Host ""
    Write-Host "--- Pinging $swarmParallel parallel scouts ---" -ForegroundColor Cyan
    try {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $jobs = @()
        for ($i = 1; $i -le $swarmParallel; $i++) {
            $jobs += Start-Job -ScriptBlock {
                param($port, $idx, $modelId)
                $body = @{
                    model            = $modelId
                    temperature      = 0.1
                    max_tokens       = 64
                    reasoning_effort = "none"
                    messages         = @(@{ role = "user"; content = "Reply with exactly: SCOUT_${idx}_OK" })
                } | ConvertTo-Json -Depth 5
                $r = Invoke-RestMethod -Uri "http://127.0.0.1:$port/v1/chat/completions" -Method Post -ContentType "application/json" -Body $body -TimeoutSec 60
                return ($r.choices[0].message.content).Trim()
            } -ArgumentList $lmPort, $i, $swarmKey
        }
        $prevEap = $ErrorActionPreference; $ErrorActionPreference = "Continue"
        $results = @($jobs | Wait-Job -Timeout 90 | Receive-Job)
        $jobs | Remove-Job -Force -ErrorAction SilentlyContinue
        $ErrorActionPreference = $prevEap
        $sw.Stop()
        if ($results.Count -eq $swarmParallel) {
            Report-Check "OK" "Parallel scouts answer" ("{0}/{1} in {2:N1} s ({3})" -f $results.Count, $swarmParallel, $sw.Elapsed.TotalSeconds, ($results -join ", "))
        } else {
            Report-Check "FAIL" "Parallel scouts answer" ("Only {0} of {1} scouts answered." -f $results.Count, $swarmParallel)
        }
    } catch {
        Report-Check "FAIL" "Parallel scouts answer" $_.Exception.Message
    }

    try {
        $dedSamples2 = (Get-Counter '\GPU Adapter Memory(*)\Dedicated Usage' -ErrorAction Stop).CounterSamples
        $shrSamples2 = (Get-Counter '\GPU Adapter Memory(*)\Shared Usage' -ErrorAction Stop).CounterSamples
        $maxDedGB2 = [math]::Round((($dedSamples2 | Measure-Object -Property CookedValue -Maximum).Maximum / 1GB), 2)
        $maxShrGB2 = [math]::Round((($shrSamples2 | Measure-Object -Property CookedValue -Maximum).Maximum / 1GB), 2)
        if ($maxShrGB2 -gt 1.5) {
            Report-Check "WARN" "VRAM after scout ping" "$maxDedGB2 GB dedicated / $maxShrGB2 GB shared (spillover)."
        } else {
            Report-Check "OK" "VRAM after scout ping" "$maxDedGB2 GB dedicated / $maxShrGB2 GB shared"
        }
    } catch { }
}

Write-Host ""
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host ("  RESULT: {0} OK, {1} worth a look, {2} to fix" -f $passCount, $warnCount, $failCount) -ForegroundColor White
Write-Host "============================================================" -ForegroundColor Cyan

if ($failCount -gt 0) { exit 1 } else { exit 0 }
