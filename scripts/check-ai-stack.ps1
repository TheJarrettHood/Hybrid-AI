<#
.SYNOPSIS
    Health check for HybridAI:
    CLI versions, 64-bit GPU VRAM + Shared spillover check, LM Studio server,
    exact local-swarm & local-coder aliases, Global AI policies (Gemini/Claude/
    OpenCode/Global Gitignore), and optional -LivePing (1024-token reasoning-safe
    coherence + JSON tool-calling test).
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

$stackHome = Join-Path $env:USERPROFILE "HybridAIStack"
$stateFile = Join-Path $stackHome "stack-state.json"
$lmPort    = 1234
$coderMode = "lmstudio"
$coderPort = 1234
$overseer  = "Gemini"
if (Test-Path $stateFile) {
    try {
        $st = Get-Content $stateFile -Raw | ConvertFrom-Json
        if ($st.lmStudioPort) { $lmPort = [int]$st.lmStudioPort }
        if ($st.coderMode)    { $coderMode = $st.coderMode }
        if ($st.coderPort)    { $coderPort = [int]$st.coderPort }
        if ($st.overseer)     { $overseer = $st.overseer }
    } catch { }
}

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
Write-Host "  HYBRIDAI - HEALTH, VRAM & GLOBAL POLICY DIAGNOSTICS" -ForegroundColor Cyan
Write-Host "  Tier 3 Overseer: $overseer" -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan

$bionicProc = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
    $_.ProcessName -match "bionic" -or $_.MainWindowTitle -match "LM Studio Bionic"
})
if ($bionicProc.Count -gt 0) {
    Report-Check "WARN" "LM Studio Bionic Active" "Allowed to run, but change GPU/Server/Load settings inside STANDARD LM Studio."
}

$cliList = @(
    @{ Name = "git";      Cmd = "git";      Flag = "--version" },
    @{ Name = "node";     Cmd = "node";     Flag = "-v" },
    @{ Name = "lms";      Cmd = "lms";      Flag = "--version" },
    @{ Name = "opencode"; Cmd = "opencode"; Flag = "--version" }
)
if ($overseer -eq "Claude") {
    $cliList += @{ Name = "claude"; Cmd = "claude"; Flag = "--version" }
}

foreach ($tool in $cliList) {
    if (Get-Command $tool.Cmd -ErrorAction SilentlyContinue) {
        $res = Invoke-NativeSafe -FilePath $tool.Cmd -Arguments @($tool.Flag)
        $ver = if ($res.Output.Count -gt 0) { $res.Output[0] } else { "installed" }
        Report-Check "OK" ("CLI: " + $tool.Name) "$ver"
    } else {
        $sev = if ($tool.Name -eq "claude") { "WARN" } else { "FAIL" }
        Report-Check $sev ("CLI: " + $tool.Name) "Not found on PATH"
    }
}

if ($RunClaudeDoctor -and (Get-Command claude -ErrorAction SilentlyContinue)) {
    Write-Host ""
    Write-Host "--- Claude Doctor ---" -ForegroundColor Cyan
    $cdRes = Invoke-NativeSafe -FilePath "claude" -Arguments @("doctor")
    foreach ($l in $cdRes.Output) { Write-Host "  $l" -ForegroundColor Gray }
}

Write-Host ""
Write-Host "--- GPU & VRAM Telemetry ---" -ForegroundColor Cyan
$gpus = @(Get-AccurateGpuInventory)
$discrete16 = @($gpus | Where-Object { $_.VramGB -ge 15.0 })
$hasIGpu    = @($gpus | Where-Object { $_.VramGB -lt 6.0 -and $_.Name -match "Intel|Radeon\(TM\) Graphics|UHD|Iris" }).Count -gt 0

foreach ($g in $gpus) {
    Report-Check "OK" "GPU Adapter" "$($g.Name) | $($g.VramGB) GB VRAM (Driver: $($g.DriverVersion))"
}
if ($discrete16.Count -eq 0) {
    Report-Check "FAIL" "16 GB+ GPU Gate" "No GPU with >= 16 GB dedicated VRAM detected."
}
if ($discrete16.Count -gt 0 -and $hasIGpu) {
    Report-Check "WARN" "Dual-GPU Rig Detected" "iGPU present alongside $($discrete16[0].Name). Ensure standard LM Studio targets ONLY discrete GPU."
}

try {
    $dedSamples = (Get-Counter '\GPU Adapter Memory(*)\Dedicated Usage' -ErrorAction Stop).CounterSamples
    $shrSamples = (Get-Counter '\GPU Adapter Memory(*)\Shared Usage' -ErrorAction Stop).CounterSamples
    $maxDedGB = [math]::Round((($dedSamples | Measure-Object -Property CookedValue -Maximum).Maximum / 1GB), 2)
    $maxShrGB = [math]::Round((($shrSamples | Measure-Object -Property CookedValue -Maximum).Maximum / 1GB), 2)
    if ($maxDedGB -gt 14.5) {
        Report-Check "WARN" "Dedicated VRAM Used" "$maxDedGB GB (close to 16 GB ceiling - keep coder ctx at 16384)"
    } else {
        Report-Check "OK" "Dedicated VRAM Used" "$maxDedGB GB"
    }
    if ($maxShrGB -gt 1.5) {
        Report-Check "WARN" "Shared GPU Memory" "$maxShrGB GB (elevated - lower coder ctx to 16384 & ensure KV Quant is ON)"
    } else {
        Report-Check "OK" "Shared GPU Memory" "$maxShrGB GB"
    }
} catch {
    Report-Check "WARN" "VRAM Counters" "Windows GPU perf counters unavailable; inspect Task Manager -> Performance -> GPU."
}

Write-Host ""
Write-Host "--- Local Inference Endpoints ---" -ForegroundColor Cyan
$loadedIds = @()
try {
    $modelsResp = Invoke-RestMethod -Uri "http://127.0.0.1:$lmPort/v1/models" -TimeoutSec 5
    $loadedIds = @($modelsResp.data | ForEach-Object { $_.id })
    Report-Check "OK" "LM Studio API :$lmPort" "Online ($($loadedIds.Count) model(s) exposed)"
} catch {
    Report-Check "FAIL" "LM Studio API :$lmPort" "Unreachable. Select [1] Start AI Stack in the HybridAI Control Panel"
}

if ($loadedIds -contains "local-swarm") {
    Report-Check "OK" "Identifier: local-swarm" "Resident and matched exactly"
} else {
    Report-Check "FAIL" "Identifier: local-swarm" "NOT loaded under alias 'local-swarm' (found: $($loadedIds -join ', '))"
}

if ($coderMode -eq "lmstudio") {
    if ($loadedIds -contains "local-coder") {
        Report-Check "OK" "Identifier: local-coder" "Resident and matched exactly"
    } else {
        Report-Check "FAIL" "Identifier: local-coder" "NOT loaded under alias 'local-coder' (found: $($loadedIds -join ', '))"
    }
} else {
    try {
        $coderResp = Invoke-RestMethod -Uri "http://127.0.0.1:$coderPort/v1/models" -TimeoutSec 5
        Report-Check "OK" "Standalone Coder :$coderPort" "Online ($($coderResp.data.Count) model(s))"
    } catch {
        Report-Check "FAIL" "Standalone Coder :$coderPort" "Unreachable on port $coderPort"
    }
}

Write-Host ""
Write-Host "--- Global AI Policies & OpenCode 2 ---" -ForegroundColor Cyan
$policyChecks = @(
    @{ Label = "Global Gemini Rules";   Path = (Join-Path $env:USERPROFILE ".gemini\AGENTS.md") },
    @{ Label = "Global Claude Rules";   Path = (Join-Path $env:USERPROFILE ".claude\CLAUDE.md") },
    @{ Label = "Global OpenCode Rules"; Path = (Join-Path $env:USERPROFILE ".config\opencode\AGENTS.md") },
    @{ Label = "Global Gitignore";      Path = (Join-Path $env:USERPROFILE ".gitignore_global") },
    @{ Label = "opencode.jsonc";        Path = (Join-Path $env:USERPROFILE ".config\opencode\opencode.jsonc") }
)
foreach ($pc in $policyChecks) {
    if (Test-Path $pc.Path) {
        Report-Check "OK" $pc.Label $pc.Path
    } else {
        Report-Check "FAIL" $pc.Label "Missing at $($pc.Path)"
    }
}

$ocRoot = Join-Path $env:USERPROFILE ".config\opencode"
foreach ($agentFile in @("swarm-scout.md", "test-triage.md", "local-coder.md", "diff-reviewer.md")) {
    $p = Join-Path $ocRoot "agents\$agentFile"
    if (Test-Path $p) {
        Report-Check "OK" "Subagent: $agentFile" "Present"
    } else {
        Report-Check "FAIL" "Subagent: $agentFile" "Missing at $p"
    }
}

$lastSyncFile = Join-Path $stackHome "last-sync.json"
if (Test-Path $lastSyncFile) {
    try {
        $sm = Get-Content $lastSyncFile -Raw | ConvertFrom-Json
        Report-Check "OK" "Last Rules Sync" "$($sm.source) at $($sm.lastSyncUtc)"
    } catch { }
}

if (Get-Command opencode -ErrorAction SilentlyContinue) {
    $ocRes = Invoke-NativeSafe -FilePath "opencode" -Arguments @("models")
    $ocModels = ($ocRes.Output -join "`n")
    if ($ocModels -match "local-swarm") {
        Report-Check "OK" "opencode models" "Discovers local-swarm"
    } else {
        Report-Check "WARN" "opencode models" "Did not see 'local-swarm' in opencode models output"
    }
}

if ($LivePing) {
    Write-Host ""
    Write-Host "--- Live Inference & Tool-Calling Ping (Reasoning-Safe 1024-Token Cap) ---" -ForegroundColor Cyan

    try {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $body1 = @{
            model       = "local-swarm"
            temperature = 0.1
            max_tokens  = 256
            messages    = @(@{ role = "user"; content = "Reply with exactly: SWARM_READY" })
        } | ConvertTo-Json -Depth 5
        $r1 = Invoke-RestMethod -Uri "http://127.0.0.1:$lmPort/v1/chat/completions" -Method Post -ContentType "application/json" -Body $body1 -TimeoutSec 60
        $sw.Stop()
        $txt1 = if ($r1.choices[0].message.content) { ($r1.choices[0].message.content).Trim() } else { "<empty>" }
        Report-Check "OK" "LivePing: local-swarm" ("{0} ms | reply: {1}" -f $sw.ElapsedMilliseconds, $txt1)
    } catch {
        Report-Check "FAIL" "LivePing: local-swarm" $_.Exception.Message
    }

    $coderUrl = if ($coderMode -eq "lmstudio") { "http://127.0.0.1:$lmPort/v1/chat/completions" } else { "http://127.0.0.1:$coderPort/v1/chat/completions" }
    try {
        $sw2 = [System.Diagnostics.Stopwatch]::StartNew()
        $body2 = @{
            model       = "local-coder"
            temperature = 0.0
            max_tokens  = 1024
            messages    = @(
                @{ role = "system"; content = "You are a concise coding assistant. Call the read_file tool immediately without lengthy reasoning." },
                @{ role = "user"; content = "Inspect lines 1 to 20 of src/app.ts using the read_file tool." }
            )
            tools       = @(
                @{
                    type     = "function"
                    function = @{
                        name        = "read_file"
                        description = "Read a line range from a source file"
                        parameters  = @{
                            type       = "object"
                            properties = @{
                                path       = @{ type = "string" }
                                start_line = @{ type = "integer" }
                                end_line   = @{ type = "integer" }
                            }
                            required   = @("path", "start_line", "end_line")
                        }
                    }
                }
            )
            tool_choice = "auto"
        } | ConvertTo-Json -Depth 10
        $r2 = Invoke-RestMethod -Uri $coderUrl -Method Post -ContentType "application/json" -Body $body2 -TimeoutSec 120
        $sw2.Stop()
        $choice2 = $r2.choices[0]
        $msg2 = $choice2.message
        if ($msg2.tool_calls -and $msg2.tool_calls.Count -gt 0) {
            $tc = $msg2.tool_calls[0].function
            Report-Check "OK" "LivePing: local-coder tool" ("{0} ms | called {1}({2})" -f $sw2.ElapsedMilliseconds, $tc.name, $tc.arguments)
        } elseif ($choice2.finish_reason -eq "length") {
            Report-Check "WARN" "LivePing: local-coder tool" ("{0} ms | hit max_tokens during reasoning; set Reasoning Effort = Low in LM Studio Inference tab." -f $sw2.ElapsedMilliseconds)
        } else {
            $snippet = if ($msg2.content) { $msg2.content.Substring(0, [Math]::Min(80, $msg2.content.Length)) } else { "<empty>" }
            Report-Check "WARN" "LivePing: local-coder tool" ("{0} ms | returned text instead of tool_call: {1}" -f $sw2.ElapsedMilliseconds, $snippet)
        }
    } catch {
        Report-Check "FAIL" "LivePing: local-coder tool" $_.Exception.Message
    }
}

Write-Host ""
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host ("  SUMMARY: {0} OK  |  {1} WARN  |  {2} FAIL" -f $passCount, $warnCount, $failCount) -ForegroundColor White
Write-Host "============================================================" -ForegroundColor Cyan

if ($failCount -gt 0) { exit 1 } else { exit 0 }
