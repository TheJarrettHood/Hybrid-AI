<#
.SYNOPSIS
    HybridAI v0.4.0 - Automated Windows 11 setup for the 3-tier Hybrid AI Coding Stack.
    - Hard 16 GB+ dedicated GPU VRAM gate (accurate 64-bit detection).
    - Preserves chosen local models:
        Tier 1: Qwen3.5 4B (local-swarm, 16K ctx)
        Tier 2: Ternary Bonsai 2.5 27B Q2_0 (local-coder, 16K VRAM-safe default)
    - Supports Gemini Pro OR Claude as Tier 3 Overseer.
    - Non-blocking LM Studio Bionic warning (informs user to edit settings in standard LM Studio).
    - Reasoning-safe 1024-token Phase 0 tests with smart truncation diagnosis.
    - Global-first AI policies (~/.gemini, ~/.claude, ~/.config/opencode, global .gitignore)
      with automatic GitHub sync from https://github.com/TheJarrettHood/Hybrid-AI.
    - Installs ONE single Desktop shortcut: HybridAI Control Panel.
#>

$ErrorActionPreference = "Stop"
$InstallerVersion = "0.4.0"
$RulesRepoUrl     = "https://github.com/TheJarrettHood/Hybrid-AI.git"

$stackHome         = Join-Path $env:USERPROFILE "HybridAIStack"
$logsDir           = Join-Path $stackHome "logs"
$scriptsInstallDir = Join-Path $stackHome "scripts"
$bundledDir        = Join-Path $stackHome "bundled-defaults"
New-Item -ItemType Directory -Force -Path $logsDir, $scriptsInstallDir, $bundledDir | Out-Null

$logFile = Join-Path $logsDir ("hybridai-v0.4.0-" + (Get-Date -Format "yyyyMMdd-HHmmss") + ".log")
$transcriptActive = $false
try {
    Start-Transcript -Path $logFile -Append | Out-Null
    $transcriptActive = $true
} catch { }

$scriptSourceDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$packageRootDir  = Split-Path -Parent $scriptSourceDir

function Write-Banner {
    param([string]$Title)
    Write-Host ""
    Write-Host "============================================================================" -ForegroundColor Cyan
    Write-Host "  $Title" -ForegroundColor Cyan
    Write-Host "============================================================================" -ForegroundColor Cyan
}

function Write-Info { param([string]$Msg) Write-Host "[INFO] $Msg" -ForegroundColor Gray }
function Write-Ok   { param([string]$Msg) Write-Host "[OK]   $Msg" -ForegroundColor Green }
function Write-Warn { param([string]$Msg) Write-Host "[WARN] $Msg" -ForegroundColor Yellow }
function Write-Err  { param([string]$Msg) Write-Host "[FAIL] $Msg" -ForegroundColor Red }

function Pause-ForUser {
    param([string]$Prompt = "Press [Enter] when ready to continue")
    Write-Host ""
    Write-Host ">>> ACTION NEEDED <<<" -ForegroundColor Magenta
    [void](Read-Host $Prompt)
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

function Invoke-NativeSafe {
    param(
        [string]$FilePath,
        [string[]]$Arguments = @(),
        [switch]$StreamOutput
    )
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

function Test-BionicRunning {
    $procs = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $_.ProcessName -match "bionic" -or $_.MainWindowTitle -match "LM Studio Bionic"
    })
    return ($procs.Count -gt 0)
}

function Show-BionicReminderIfNeeded {
    param([string]$Context = "changing LM Studio settings")
    if (Test-BionicRunning) {
        Write-Host ""
        Write-Warn "LM Studio Bionic is currently running on your PC."
        Write-Host "  INFO: Setup will continue normally (not blocked)." -ForegroundColor Yellow
        Write-Host "  IMPORTANT: When $Context, make sure you switch to STANDARD LM Studio" -ForegroundColor Yellow
        Write-Host "  (NOT LM Studio Bionic), because Bionic hides or moves Developer/Load controls." -ForegroundColor Yellow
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

        $vendor = "Other"
        if ($name -match "AMD|Radeon") { $vendor = "AMD" }
        elseif ($name -match "NVIDIA|GeForce|RTX|GTX|Quadro") { $vendor = "NVIDIA" }
        elseif ($name -match "Intel") { $vendor = "Intel" }

        $vramGB = [math]::Round(($bytes / 1GB), 2)
        $results += [PSCustomObject]@{
            Name          = $name
            Vendor        = $vendor
            DriverVersion = $g.DriverVersion
            VramBytes     = $bytes
            VramGB        = $vramGB
        }
    }
    return $results
}

function Refresh-SessionPath {
    $machinePath = [System.Environment]::GetEnvironmentVariable("Path", "Machine")
    $userPath    = [System.Environment]::GetEnvironmentVariable("Path", "User")
    $extras = @(
        (Join-Path $env:USERPROFILE ".lmstudio\bin"),
        (Join-Path $env:LOCALAPPDATA "Programs\T3 Code"),
        (Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Links"),
        (Join-Path $env:APPDATA "npm")
    ) | Where-Object { Test-Path $_ }

    $parts = @()
    if ($machinePath) { $parts += ($machinePath -split ';') }
    if ($userPath)    { $parts += ($userPath -split ';') }
    $parts += $extras

    $dedup = New-Object System.Collections.Generic.List[string]
    $seen  = @{}
    foreach ($p in $parts) {
        $trimmed = $p.Trim()
        if ($trimmed -and -not $seen.ContainsKey($trimmed.ToLower())) {
            $seen[$trimmed.ToLower()] = $true
            $dedup.Add($trimmed)
        }
    }
    $env:Path = ($dedup -join ';')
}

function Install-WingetPackage {
    param(
        [string]$Id,
        [string]$DisplayName,
        [string]$VerifyCmd = ""
    )
    if ($VerifyCmd -and (Get-Command $VerifyCmd -ErrorAction SilentlyContinue)) {
        Write-Ok "$DisplayName is already installed ($VerifyCmd found)."
        return $true
    }
    Write-Info "Installing $DisplayName ($Id) via WinGet..."
    $wingetArgs = @(
        "install", "--id", $Id, "--exact",
        "--accept-package-agreements", "--accept-source-agreements",
        "--silent"
    )
    $proc = Start-Process -FilePath "winget" -ArgumentList $wingetArgs -Wait -NoNewWindow -PassThru
    Refresh-SessionPath
    if ($proc.ExitCode -eq 0 -or $proc.ExitCode -eq -1978335189) {
        Write-Ok "$DisplayName ready."
        return $true
    }
    Write-Warn "WinGet returned exit code $($proc.ExitCode) for $DisplayName. Retrying interactively..."
    $wingetArgs2 = @("install", "--id", $Id, "--exact", "--accept-package-agreements", "--accept-source-agreements")
    $proc2 = Start-Process -FilePath "winget" -ArgumentList $wingetArgs2 -Wait -NoNewWindow -PassThru
    Refresh-SessionPath
    if ($proc2.ExitCode -eq 0 -or $proc2.ExitCode -eq -1978335189) {
        Write-Ok "$DisplayName ready."
        return $true
    }
    return $false
}

function Get-LmsModelList {
    $models = @()
    $res = Invoke-NativeSafe -FilePath "lms" -Arguments @("ls", "--json")
    $jsonOut = ($res.Output -join "`n").Trim()
    if (-not [string]::IsNullOrWhiteSpace($jsonOut)) {
        try {
            $parsed = $jsonOut | ConvertFrom-Json
            foreach ($item in $parsed) {
                $key = if ($item.modelKey) { $item.modelKey } elseif ($item.path) { $item.path } elseif ($item.indexedModelIdentifier) { $item.indexedModelIdentifier } else { $null }
                if ($key) {
                    $sizeGB = if ($item.sizeBytes) { [math]::Round(($item.sizeBytes / 1GB), 2) } else { 0 }
                    $models += [PSCustomObject]@{ Key = $key; SizeGB = $sizeGB; Type = $item.type }
                }
            }
        } catch { }
    }

    if ($models.Count -eq 0) {
        $resPlain = Invoke-NativeSafe -FilePath "lms" -Arguments @("ls")
        foreach ($line in $resPlain.Output) {
            if ($line -match "^\s*([a-zA-Z0-9._/\-]+/[a-zA-Z0-9._/\-]+)") {
                $models += [PSCustomObject]@{ Key = $Matches[1]; SizeGB = 0; Type = "llm" }
            }
        }
    }
    return @($models | Where-Object { $_.Type -ne "embedding" })
}

function Select-ModelKey {
    param(
        [array]$Models,
        [string]$RoleName,
        [string]$Pattern
    )
    $matchedModels = @($Models | Where-Object { $_.Key -match $Pattern })
    if ($matchedModels.Count -eq 1) {
        Write-Ok "Auto-matched $RoleName -> $($matchedModels[0].Key) ($($matchedModels[0].SizeGB) GB)"
        return $matchedModels[0].Key
    }
    if ($matchedModels.Count -gt 1) {
        Write-Host ""
        Write-Host "Multiple downloaded models match $RoleName ($Pattern):" -ForegroundColor Yellow
        for ($i = 0; $i -lt $matchedModels.Count; $i++) {
            Write-Host ("  [{0}] {1} ({2} GB)" -f ($i + 1), $matchedModels[$i].Key, $matchedModels[$i].SizeGB)
        }
        $sel = Read-Host "Enter number (default 1)"
        $idx = 0
        if ($sel -match "^\d+$") {
            $tryIdx = [int]$sel - 1
            if ($tryIdx -ge 0 -and $tryIdx -lt $matchedModels.Count) { $idx = $tryIdx }
        }
        return $matchedModels[$idx].Key
    }

    if ($Models.Count -gt 0) {
        Write-Host ""
        Write-Host "Could not auto-match $RoleName. Downloaded models in LM Studio:" -ForegroundColor Yellow
        for ($i = 0; $i -lt $Models.Count; $i++) {
            Write-Host ("  [{0}] {1} ({2} GB)" -f ($i + 1), $Models[$i].Key, $Models[$i].SizeGB)
        }
        Write-Host "  [0] Download it now in LM Studio Discover tab and re-scan"
        $sel = Read-Host "Pick number for $RoleName (or 0 to re-scan)"
        if ($sel -match "^\d+$" -and [int]$sel -gt 0 -and [int]$sel -le $Models.Count) {
            return $Models[[int]$sel - 1].Key
        }
    }
    return ""
}

function Create-DesktopShortcut {
    param([string]$Name, [string]$TargetPath, [string]$Description)
    try {
        $desktop = [Environment]::GetFolderPath("Desktop")
        $lnkPath = Join-Path $desktop "$Name.lnk"
        $shell = New-Object -ComObject WScript.Shell
        $sc = $shell.CreateShortcut($lnkPath)
        $sc.TargetPath = $TargetPath
        $sc.WorkingDirectory = Split-Path -Parent $TargetPath
        $sc.Description = $Description
        $sc.Save()
        Write-Ok "Created Desktop shortcut: $Name"
    } catch {
        Write-Warn "Could not create Desktop shortcut '$Name': $($_.Exception.Message)"
    }
}

try {
    Refresh-SessionPath

    # =========================================================================
    Write-Banner "HYBRIDAI v$InstallerVersion - STEP 1 / 9 : GPU 16 GB+ GATE, DRIVERS & OVERSEER"

    $osInfo = Get-CimInstance Win32_OperatingSystem
    Write-Info "OS: $($osInfo.Caption) (Build $($osInfo.BuildNumber))"

    $gpus = @(Get-AccurateGpuInventory)
    if ($gpus.Count -eq 0) {
        Write-Err "Could not detect any GPU adapter on this system. Setup cannot continue."
        exit 1
    }

    Write-Host ""
    Write-Host "Detected GPU Adapter(s):" -ForegroundColor White
    foreach ($g in $gpus) {
        $tag = if ($g.VramGB -ge 15.0) { "[PASS - 16 GB+]" } else { "[Under 16 GB]" }
        $col = if ($g.VramGB -ge 15.0) { "Green" } else { "DarkGray" }
        Write-Host ("  - {0} | {1} GB VRAM | Driver: {2}  {3}" -f $g.Name, $g.VramGB, $g.DriverVersion, $tag) -ForegroundColor $col
    }

    # HARD 16 GB VRAM GATE
    $qualifyingGpus = @($gpus | Where-Object { $_.VramGB -ge 15.0 } | Sort-Object -Property VramGB -Descending)
    if ($qualifyingGpus.Count -eq 0) {
        Write-Host ""
        Write-Host "============================================================================" -ForegroundColor Red
        Write-Host "  INSTALLATION BLOCKED: 16 GB+ DEDICATED GPU VRAM REQUIRED" -ForegroundColor Red
        Write-Host "============================================================================" -ForegroundColor Red
        Write-Host "  HybridAI co-loads BOTH:" -ForegroundColor White
        Write-Host "    - Tier 1: Qwen3.5 4B (4-way parallel swarm, ~3.8 GB VRAM)" -ForegroundColor White
        Write-Host "    - Tier 2: Ternary Bonsai 2.5 27B Q2_0 (16K ctx, ~8.2-8.8 GB VRAM)" -ForegroundColor White
        Write-Host "  Together with Windows/driver overhead (~1.0-1.5 GB), a GPU with at least" -ForegroundColor White
        Write-Host "  16 GB of dedicated VRAM is required so models do not spill over PCIe." -ForegroundColor White
        Write-Host ""
        Write-Host "  No 16 GB+ GPU was detected on this machine. Exiting HybridAI v$InstallerVersion." -ForegroundColor Red
        exit 1
    }

    $primaryGpu = $qualifyingGpus[0]
    $secondaryIGpus = @($gpus | Where-Object { $_.Name -ne $primaryGpu.Name -and $_.VramGB -lt 6.0 })
    Write-Host ""
    Write-Ok "16 GB+ GPU Gate PASSED: $($primaryGpu.Name) ($($primaryGpu.VramGB) GB VRAM)"

    if ($secondaryIGpus.Count -gt 0) {
        Write-Warn "Integrated GPU also detected: $(($secondaryIGpus | ForEach-Object { $_.Name }) -join ', ')"
        Write-Warn "In Step 3, ensure standard LM Studio targets ONLY '$($primaryGpu.Name)' (NOT the iGPU)."
    }

    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
        Write-Err "WinGet is required but was not found. Install 'App Installer' from Microsoft Store and re-run."
        exit 1
    }

    $driverUrl = switch ($primaryGpu.Vendor) {
        "AMD"    { "https://www.amd.com/en/support/download/drivers.html" }
        "NVIDIA" { "https://www.nvidia.com/Download/index.aspx" }
        "Intel"  { "https://www.intel.com/content/www/us/en/download-center/home.html" }
        default  { "" }
    }
    $driverLabel = switch ($primaryGpu.Vendor) {
        "AMD"    { "AMD Adrenalin drivers (essential for RDNA 4 / ROCm)" }
        "NVIDIA" { "NVIDIA GPU drivers (essential for CUDA)" }
        "Intel"  { "Intel Arc graphics drivers" }
        default  { "GPU drivers" }
    }

    $drvAnswer = Read-Host "Are your $driverLabel up to date? (Y to continue / N to open driver download page)"
    if ($drvAnswer -match "^(?i)n" -and $driverUrl) {
        Start-Process $driverUrl
        Pause-ForUser "Install the latest GPU driver (reboot if required), then press [Enter] to continue"
    }

    Write-Host ""
    Write-Host "Choose your Tier 3 Frontier Overseer:" -ForegroundColor Yellow
    Write-Host "  [1] Gemini  (Gemini Pro via Google Antigravity in T3 Code)" -ForegroundColor White
    Write-Host "  [2] Claude  (Claude / Claude Code via Anthropic in T3 Code)" -ForegroundColor White
    $ovChoice = Read-Host "Enter 1 for Gemini or 2 for Claude (default 1)"
    $overseer = if ($ovChoice -eq "2") { "Claude" } else { "Gemini" }
    Write-Ok "Selected Tier 3 Frontier Overseer: $overseer"

    # =========================================================================
    Write-Banner "STEP 2 / 9 : INSTALL CORE TOOLS (GIT, NODE 22+, LM STUDIO, OPENCODE 2, T3 CODE)"

    Install-WingetPackage -Id "Git.Git" -DisplayName "Git" -VerifyCmd "git" | Out-Null
    Install-WingetPackage -Id "OpenJS.NodeJS.LTS" -DisplayName "Node.js LTS" -VerifyCmd "node" | Out-Null

    if (Get-Command node -ErrorAction SilentlyContinue) {
        $nVer = (Invoke-NativeSafe -FilePath "node" -Arguments @("-v")).Output | Select-Object -First 1
        Write-Info "Node.js version: $nVer"
    }

    $lmsExe = Join-Path $env:LOCALAPPDATA "Programs\LM Studio\LM Studio.exe"
    if (Test-Path $lmsExe) {
        Write-Ok "Standard LM Studio is already installed at $lmsExe."
    } else {
        Write-Info "Installing standard LM Studio (Native Windows)..."
        Install-WingetPackage -Id "ElementLabs.LMStudio" -DisplayName "Standard LM Studio (Native Windows)" | Out-Null
    }

    if (Get-Command opencode -ErrorAction SilentlyContinue) {
        $ocV = (Invoke-NativeSafe -FilePath "opencode" -Arguments @("--version")).Output | Select-Object -First 1
        Write-Ok "OpenCode CLI already installed: $ocV"
    } else {
        $ocOk = Install-WingetPackage -Id "Anomaly.OpenCode" -DisplayName "OpenCode 2 (Native WinGet)" -VerifyCmd "opencode"
        if (-not $ocOk -and -not (Get-Command opencode -ErrorAction SilentlyContinue)) {
            Write-Warn "WinGet install for Anomaly.OpenCode did not complete cleanly. Falling back to npm install..."
            $null = Invoke-NativeSafe -FilePath "npm" -Arguments @("install", "-g", "@opencode/cli") -StreamOutput
            Refresh-SessionPath
        }
    }

    if ($overseer -eq "Claude") {
        if (Get-Command claude -ErrorAction SilentlyContinue) {
            $clV = (Invoke-NativeSafe -FilePath "claude" -Arguments @("--version")).Output | Select-Object -First 1
            Write-Ok "Claude Code CLI already installed: $clV"
        } else {
            Write-Info "Installing Claude Code CLI (@anthropic-ai/claude-code)..."
            $null = Invoke-NativeSafe -FilePath "npm" -Arguments @("install", "-g", "@anthropic-ai/claude-code") -StreamOutput
            Refresh-SessionPath
            if (Get-Command claude -ErrorAction SilentlyContinue) {
                Write-Ok "Claude Code CLI installed."
            } else {
                Write-Warn "Claude Code CLI did not appear on PATH automatically. You can still use Claude inside T3 Code."
            }
        }
    }

    $t3ExeCandidates = @(
        (Join-Path $env:LOCALAPPDATA "Programs\T3 Code\T3 Code.exe"),
        (Join-Path $env:LOCALAPPDATA "T3 Code\T3 Code.exe")
    )
    $t3Installed = ($t3ExeCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1)
    if ($t3Installed -or (Get-Command t3 -ErrorAction SilentlyContinue)) {
        Write-Ok "T3 Code is already installed."
    } else {
        Write-Info "Installing T3 Code via official PowerShell installer..."
        try {
            Invoke-RestMethod -Uri "https://t3.codes/install.ps1" | Invoke-Expression
            Refresh-SessionPath
            Write-Ok "T3 Code installer finished."
        } catch {
            Write-Warn "Automated T3 Code installer reported an issue: $($_.Exception.Message)"
            Write-Warn "Install T3 Code manually from https://t3.codes and continue."
            Pause-ForUser "Press [Enter] once T3 Code is installed"
        }
    }

    # =========================================================================
    Write-Banner "STEP 3 / 9 : STANDARD LM STUDIO GLOBAL SETTINGS"

    Show-BionicReminderIfNeeded -Context "changing GPU, Runtime, and Server settings below"

    Refresh-SessionPath
    if (Test-Path $lmsExe) {
        Write-Info "Launching standard LM Studio ($lmsExe)..."
        Start-Process $lmsExe
    } else {
        Write-Warn "Open standard 'LM Studio' from the Start Menu to verify the settings below."
    }

    $runtimeTip = switch ($primaryGpu.Vendor) {
        "AMD"    { "ROCm llama.cpp (Windows) or Vulkan llama.cpp (NOT CPU llama.cpp)" }
        "NVIDIA" { "CUDA llama.cpp (Windows) (NOT CPU llama.cpp)" }
        default  { "Vulkan / GPU-accelerated llama.cpp (NOT CPU llama.cpp)" }
    }

    Write-Host ""
    Write-Host "NOTE: Make sure all settings below are changed in STANDARD LM Studio (not Bionic)." -ForegroundColor Yellow
    Write-Host ""
    Write-Host "Verify these ONE-TIME global settings inside standard LM Studio:" -ForegroundColor Cyan
    Write-Host "  1. Enable Developer Mode (if hidden):" -ForegroundColor White
    Write-Host "       - Bottom-left corner mode switcher -> select 'Developer' (not 'User')." -ForegroundColor Gray
    Write-Host "  2. App Settings (Ctrl + ,) -> Hardware:" -ForegroundColor White
    Write-Host "       - Select ONLY '$($primaryGpu.Name)' (UNCHECK any integrated GPU)." -ForegroundColor Gray
    Write-Host "  3. Runtime tab (App Settings or Developer):" -ForegroundColor White
    Write-Host "       - Active GGUF runtime: $runtimeTip" -ForegroundColor Gray
    Write-Host "       - Confirm llama.cpp build is >= b11556 (e.g., v2.89.0 / b13489+)." -ForegroundColor Gray
    Write-Host "  4. Developer tab (terminal icon) -> Server Settings:" -ForegroundColor White
    Write-Host "       - Turn OFF 'Only Keep Last JIT Loaded Model' (Auto-Evict = OFF)." -ForegroundColor Gray
    Write-Host "       - Set Idle TTL to 60 minutes (3600s) or OFF." -ForegroundColor Gray
    Write-Host ""
    Write-Host "  (Per-model Load settings come next in Step 4 AFTER both models are downloaded.)" -ForegroundColor DarkGray

    $lmsReady = $false
    while (-not $lmsReady) {
        Pause-ForUser "Complete the 4 global checks in standard LM Studio above, then press [Enter]"
        Refresh-SessionPath
        if (Get-Command lms -ErrorAction SilentlyContinue) {
            $lmsVerCheck = (Invoke-NativeSafe -FilePath "lms" -Arguments @("--version")).Output | Select-Object -First 1
            $lmsReady = $true
            Write-Ok "Verified 'lms' CLI: $lmsVerCheck"
        } else {
            Write-Warn "'lms' CLI is still not on PATH. Open the Developer tab in standard LM Studio to register the CLI."
            $retry = Read-Host "Press [Enter] to check again, or type Q to abort"
            if ($retry -match "^(?i)q") { exit 1 }
        }
    }

    # =========================================================================
    Write-Banner "STEP 4 / 9 : DOWNLOAD MODELS, PER-MODEL LOAD SETTINGS & CO-LOAD"

    $lmPort    = 1234
    $swarmCtx  = 16384
    $coderCtx  = 16384   # VRAM-safe 16K default (prevents Shared GPU Memory spillover on 16 GB GPUs)
    $ttlSec    = 3600    # 60-min TTL avoids breaking custom aliases on short pauses
    $coderMode = "lmstudio"
    $coderPort = 1234

    Write-Host "--- Step 4a: Verify / Download Both Models ---" -ForegroundColor Cyan
    $downloaded = Get-LmsModelList

    $swarmKey = Select-ModelKey -Models $downloaded -RoleName "Tier 1 Swarm (Qwen3.5 4B)" -Pattern "qwen.*3\.?5.*4b|qwen3\.5-4b"
    while ([string]::IsNullOrWhiteSpace($swarmKey)) {
        Write-Info "Attempting automated download of Qwen3.5 4B via 'lms get'..."
        $null = Invoke-NativeSafe -FilePath "lms" -Arguments @("get", "qwen3.5-4b", "-y") -StreamOutput
        $downloaded = Get-LmsModelList
        $swarmKey = Select-ModelKey -Models $downloaded -RoleName "Tier 1 Swarm (Qwen3.5 4B)" -Pattern "qwen.*3\.?5.*4b|qwen3\.5-4b"
        if ([string]::IsNullOrWhiteSpace($swarmKey)) {
            Write-Host "In standard LM Studio -> Discover tab (magnifying glass), download: Qwen3.5 4B (Q4_K_M or Q6_K)." -ForegroundColor Yellow
            Pause-ForUser "Press [Enter] after Qwen3.5 4B finishes downloading"
            $downloaded = Get-LmsModelList
            $swarmKey = Select-ModelKey -Models $downloaded -RoleName "Tier 1 Swarm (Qwen3.5 4B)" -Pattern "qwen.*3\.?5.*4b|qwen3\.5-4b"
        }
    }

    $coderKey = Select-ModelKey -Models $downloaded -RoleName "Tier 2 Coder (Ternary Bonsai 2.5 27B Q2_0)" -Pattern "bonsai.*2\.?5|bonsai.*27b"
    while ([string]::IsNullOrWhiteSpace($coderKey)) {
        Write-Info "Attempting automated download of Ternary Bonsai 2.5 27B (Q2_0) via 'lms get'..."
        $null = Invoke-NativeSafe -FilePath "lms" -Arguments @("get", "bonsai-2.5-27b", "-y") -StreamOutput
        $downloaded = Get-LmsModelList
        $coderKey = Select-ModelKey -Models $downloaded -RoleName "Tier 2 Coder (Ternary Bonsai 2.5 27B Q2_0)" -Pattern "bonsai.*2\.?5|bonsai.*27b"
        if ([string]::IsNullOrWhiteSpace($coderKey)) {
            Write-Host ""
            Write-Host "In standard LM Studio -> Discover tab, download: Ternary Bonsai 2.5 27B (GGUF Q2_0, ~7.6 GB)." -ForegroundColor Yellow
            Write-Host "  (Or type PLANB below if running standalone PrismML llama-server on port 1235.)" -ForegroundColor DarkGray
            $ans = Read-Host "Press [Enter] after download completes, or type PLANB for standalone llama-server"
            if ($ans -match "^(?i)planb") {
                $coderMode = "standalone"
                $coderPort = 1235
                $coderKey  = "local-coder"
                break
            }
            $downloaded = Get-LmsModelList
            $coderKey = Select-ModelKey -Models $downloaded -RoleName "Tier 2 Coder" -Pattern "bonsai|qwen.*9b|gemma.*12b"
        }
    }

    Write-Host ""
    Write-Host "--- Step 4b: Configure Per-Model Load Settings (Now That Models Are Downloaded) ---" -ForegroundColor Cyan
    Show-BionicReminderIfNeeded -Context "changing the per-model Load settings below"
    Write-Host "In STANDARD LM Studio, click 'Library' (left sidebar) -> 'My Models':" -ForegroundColor Yellow
    Write-Host ""
    Write-Host "  [Model 1] $swarmKey (Tier 1 - Local Swarm):" -ForegroundColor White
    Write-Host "    1. Under the Actions column on its row, click the GEAR icon (next to '...')." -ForegroundColor Gray
    Write-Host "    2. Click the 'Load' sub-tab (between 'Info' and 'Inference'). Do NOT stay on 'Inference'." -ForegroundColor Gray
    Write-Host "    3. Set: Context Length = $swarmCtx | GPU Offload = Max | Flash Attention = ON" -ForegroundColor Gray
    Write-Host "            Max Concurrent Predictions = 4 | Unified KV Cache = ON" -ForegroundColor Gray
    if ($coderMode -eq "lmstudio") {
        Write-Host ""
        Write-Host "  [Model 2] $coderKey (Tier 2 - Local Coder):" -ForegroundColor White
        Write-Host "    1. Click the GEAR icon under Actions -> click the 'Load' sub-tab." -ForegroundColor Gray
        Write-Host "    2. Set: Context Length = $coderCtx | GPU Offload = Max | Flash Attention = ON" -ForegroundColor Gray
        Write-Host "            Max Concurrent Predictions = 1" -ForegroundColor Gray
        Write-Host "    3. K/V Cache Quantization: flip the toggle to ON." -ForegroundColor Gray
        Write-Host "       (If K/V dropdowns expand below it, pick Q8_0; if single toggle, just leave it ON.)" -ForegroundColor Gray
        Write-Host "    4. Recommended (prevents overthinking loops): click 'Inference' sub-tab -> Reasoning" -ForegroundColor Gray
        Write-Host "       -> set Reasoning Effort to Low." -ForegroundColor Gray
    }
    Write-Host ""
    $null = Read-Host "Press [Enter] once those Load settings are set in standard LM Studio (or if already saved)"

    Write-Host ""
    Write-Host "--- Step 4c: Start Local Server & Co-Load Both Models ---" -ForegroundColor Cyan
    Write-Info "Starting LM Studio API server on http://127.0.0.1:$lmPort..."
    $srvStart = Invoke-NativeSafe -FilePath "lms" -Arguments @("server", "start", "--port", "$lmPort")
    foreach ($l in $srvStart.Output) { Write-Host "  $l" -ForegroundColor DarkGray }
    Start-Sleep -Seconds 2

    Write-Info "Unloading any stale models before clean dual-model load..."
    $unloadRes = Invoke-NativeSafe -FilePath "lms" -Arguments @("unload", "--all")
    foreach ($l in $unloadRes.Output) { Write-Host "  $l" -ForegroundColor DarkGray }

    Write-Info "Loading Tier 1 (local-swarm = $swarmKey | ctx=$swarmCtx | --gpu max | ttl=$ttlSec)..."
    $load1 = Invoke-NativeSafe -FilePath "lms" -Arguments @("load", $swarmKey, "--identifier", "local-swarm", "--context-length", "$swarmCtx", "--gpu", "max", "--ttl", "$ttlSec") -StreamOutput
    if ($load1.ExitCode -ne 0) {
        Write-Err "Failed to load local-swarm (exit code $($load1.ExitCode)). Check standard LM Studio logs."
        exit 1
    }

    if ($coderMode -eq "lmstudio") {
        Write-Info "Loading Tier 2 (local-coder = $coderKey | ctx=$coderCtx | --gpu max | ttl=$ttlSec)..."
        $load2 = Invoke-NativeSafe -FilePath "lms" -Arguments @("load", $coderKey, "--identifier", "local-coder", "--context-length", "$coderCtx", "--gpu", "max", "--ttl", "$ttlSec") -StreamOutput
        if ($load2.ExitCode -ne 0) {
            Write-Err "Failed to load local-coder (exit code $($load2.ExitCode)). Check standard LM Studio VRAM/runtime."
            exit 1
        }
    } else {
        Write-Warn "Plan B selected: ensure standalone PrismML llama-server is running on http://127.0.0.1:$coderPort"
        Pause-ForUser "Start PrismML llama-server on port $coderPort, then press [Enter] to run Phase 0 smoke tests"
    }

    # =========================================================================
    Write-Banner "STEP 5 / 9 : PHASE 0 GO/NO-GO (COHERENCE + TOOL-CALLING + VRAM LOAD TEST)"

    $phase0Passed = $false
    while (-not $phase0Passed) {
        $swarmOk = $false
        $coderCoherent = $false
        $coderToolOk = $false

        Write-Info "Verifying dual-model residency at http://127.0.0.1:$lmPort/v1/models..."
        $exposed = @()
        try {
            $mResp = Invoke-RestMethod -Uri "http://127.0.0.1:$lmPort/v1/models" -TimeoutSec 10
            $exposed = @($mResp.data | ForEach-Object { $_.id })
            Write-Ok "LM Studio exposed identifiers: $($exposed -join ', ')"
        } catch {
            Write-Err "Cannot reach LM Studio server on port $lmPort."
        }

        Write-Info "Running 4-way parallel read/burst test on local-swarm..."
        try {
            $jobs = @()
            for ($i = 1; $i -le 4; $i++) {
                $jobs += Start-Job -ScriptBlock {
                    param($port, $idx)
                    $body = @{
                        model       = "local-swarm"
                        temperature = 0.1
                        max_tokens  = 128
                        messages    = @(@{ role = "user"; content = "Scout $idx check-in. Reply with exactly: SCOUT_${idx}_OK" })
                    } | ConvertTo-Json -Depth 5
                    $r = Invoke-RestMethod -Uri "http://127.0.0.1:$port/v1/chat/completions" -Method Post -ContentType "application/json" -Body $body -TimeoutSec 60
                    return $r.choices[0].message.content
                } -ArgumentList $lmPort, $i
            }
            $prevEap = $ErrorActionPreference
            $ErrorActionPreference = "Continue"
            $results = @($jobs | Wait-Job -Timeout 90 | Receive-Job)
            $jobs | Remove-Job -Force -ErrorAction SilentlyContinue
            $ErrorActionPreference = $prevEap

            if ($results.Count -eq 4) {
                $swarmOk = $true
                Write-Ok "4-way parallel swarm burst succeeded ($($results.Count)/4 responses)."
            } else {
                Write-Warn "Swarm burst returned $($results.Count)/4 responses."
            }
        } catch {
            Write-Warn "Swarm burst test error: $($_.Exception.Message)"
        }

        $coderUrl = if ($coderMode -eq "lmstudio") { "http://127.0.0.1:$lmPort/v1/chat/completions" } else { "http://127.0.0.1:$coderPort/v1/chat/completions" }
        Write-Info "Testing Tier 2 (local-coder) coherence (1024-token reasoning-safe cap)..."
        try {
            $swC = [System.Diagnostics.Stopwatch]::StartNew()
            $bodyCoh = @{
                model       = "local-coder"
                temperature = 0.0
                max_tokens  = 1024
                messages    = @(@{ role = "user"; content = "Write a 1-line Python function add(a, b) that returns a + b. No extra commentary." })
            } | ConvertTo-Json -Depth 5
            $rCoh = Invoke-RestMethod -Uri $coderUrl -Method Post -ContentType "application/json" -Body $bodyCoh -TimeoutSec 120
            $swC.Stop()
            $cohChoice = $rCoh.choices[0]
            $cohText = if ($cohChoice.message.content) { ($cohChoice.message.content).Trim() } else { "" }
            Write-Host "  Coder reply ($($swC.ElapsedMilliseconds) ms | finish=$($cohChoice.finish_reason)): $cohText" -ForegroundColor White
            if ($cohText -match "def\s+add" -and $cohText -match "return") {
                $coderCoherent = $true
                Write-Ok "Tier 2 coherence check PASSED."
            } elseif ($cohChoice.finish_reason -eq "length" -and ($cohText -match "def\s+add" -or $cohChoice.message.reasoning_content)) {
                Write-Warn "Tier 2 output was coherent but hit max_tokens inside its reasoning block."
                Write-Warn "Tip: In standard LM Studio -> Library -> My Models -> Bonsai gear -> Inference -> Reasoning, set Effort = Low."
            } else {
                Write-Err "Tier 2 coherence check FAILED (check llama.cpp runtime >= b11556 and ensure GPU runtime is selected)."
            }
        } catch {
            Write-Err "Tier 2 coherence test failed: $($_.Exception.Message)"
        }

        Write-Info "Testing Tier 2 (local-coder) JSON tool-calling (1024-token reasoning-safe cap)..."
        try {
            $bodyTool = @{
                model       = "local-coder"
                temperature = 0.0
                max_tokens  = 1024
                messages    = @(
                    @{ role = "system"; content = "You are a concise coding agent. Immediately invoke the edit_file tool without lengthy prose." },
                    @{ role = "user"; content = "Update src/config.ts to set timeoutMs to 5000 using edit_file." }
                )
                tools       = @(
                    @{
                        type     = "function"
                        function = @{
                            name        = "edit_file"
                            description = "Apply a scoped edit to a file"
                            parameters  = @{
                                type       = "object"
                                properties = @{
                                    path    = @{ type = "string" }
                                    summary = @{ type = "string" }
                                }
                                required   = @("path", "summary")
                            }
                        }
                    }
                )
                tool_choice = "auto"
            } | ConvertTo-Json -Depth 10
            $rTool = Invoke-RestMethod -Uri $coderUrl -Method Post -ContentType "application/json" -Body $bodyTool -TimeoutSec 120
            $tChoice = $rTool.choices[0]
            $tMsg = $tChoice.message
            if ($tMsg.tool_calls -and $tMsg.tool_calls.Count -gt 0) {
                $fn = $tMsg.tool_calls[0].function
                $coderToolOk = $true
                Write-Ok "Tier 2 JSON tool-call PASSED: $($fn.name)($($fn.arguments))"
            } elseif ($tChoice.finish_reason -eq "length") {
                Write-Warn "Tier 2 hit max_tokens during reasoning before calling edit_file. Set Reasoning Effort = Low in LM Studio."
            } else {
                Write-Warn "Tier 2 did not emit a structured tool_call object. Output: $($tMsg.content)"
            }
        } catch {
            Write-Warn "Tier 2 tool-call test error: $($_.Exception.Message)"
        }

        try {
            $dedGB = [math]::Round((((Get-Counter '\GPU Adapter Memory(*)\Dedicated Usage' -ErrorAction Stop).CounterSamples | Measure-Object -Property CookedValue -Maximum).Maximum / 1GB), 2)
            $shrGB = [math]::Round((((Get-Counter '\GPU Adapter Memory(*)\Shared Usage' -ErrorAction Stop).CounterSamples | Measure-Object -Property CookedValue -Maximum).Maximum / 1GB), 2)
            Write-Info "GPU Memory Under Load -> Dedicated: $dedGB GB | Shared: $shrGB GB"
            if ($shrGB -gt 1.5) {
                Write-Warn "Shared GPU Memory is elevated ($shrGB GB). Verify KV Cache Quantization is ON and coder ctx is 16384."
            } else {
                Write-Ok "Dedicated VRAM looks healthy with low Shared spillover."
            }
        } catch {
            Write-Info "Check Task Manager -> Performance -> GPU to confirm Dedicated VRAM <= ~14.5 GB and Shared stays flat."
        }

        if ($swarmOk -and $coderCoherent -and $coderToolOk) {
            Write-Ok "PHASE 0 GO/NO-GO: ALL CHECKS PASSED!"
            $phase0Passed = $true
        } else {
            Write-Host ""
            Write-Warn "One or more Phase 0 checks did not pass cleanly."
            Write-Host "Choose how to proceed:" -ForegroundColor Yellow
            Write-Host "  [1] Re-run Phase 0 test (after adjusting standard LM Studio runtime / Reasoning Effort = Low)"
            Write-Host "  [2] Switch Tier 2 to Plan B: Standalone PrismML llama-server on port 1235 (keeps Bonsai 2.5 27B)"
            Write-Host "  [3] Switch Tier 2 to a different downloaded model in LM Studio (e.g., Qwen3.5 9B / Gemma 4 12B fallback)"
            Write-Host "  [4] Continue setup anyway"
            $choice = Read-Host "Enter choice (1-4)"
            switch ($choice) {
                "2" {
                    $coderMode = "standalone"
                    $coderPort = 1235
                    $coderKey  = "local-coder"
                    $null = Invoke-NativeSafe -FilePath "lms" -Arguments @("unload", "local-coder")
                    Pause-ForUser "Start your PrismML llama-server on http://127.0.0.1:1235, then press [Enter]"
                }
                "3" {
                    $coderMode = "lmstudio"
                    $coderPort = $lmPort
                    $null = Invoke-NativeSafe -FilePath "lms" -Arguments @("unload", "local-coder")
                    $downloaded = Get-LmsModelList
                    $newKey = Select-ModelKey -Models $downloaded -RoleName "Fallback Tier 2 Coder" -Pattern "qwen.*9b|gemma.*12b|bonsai"
                    if ($newKey) {
                        $coderKey = $newKey
                        $null = Invoke-NativeSafe -FilePath "lms" -Arguments @("load", $coderKey, "--identifier", "local-coder", "--context-length", "$coderCtx", "--gpu", "max", "--ttl", "$ttlSec") -StreamOutput
                    }
                }
                "4" {
                    $phase0Passed = $true
                }
                default {
                    Show-BionicReminderIfNeeded -Context "adjusting LM Studio runtime or Reasoning settings"
                    Pause-ForUser "Adjust standard LM Studio settings if needed, then press [Enter] to re-test"
                }
            }
        }
    }

    # =========================================================================
    Write-Banner "STEP 6 / 9 : OPENCODE 2 CONFIG & GLOBAL AUTO-SYNC POLICIES"

    $ocDir = Join-Path $env:USERPROFILE ".config\opencode"
    New-Item -ItemType Directory -Force -Path $ocDir | Out-Null

    $coderProviderRef = if ($coderMode -eq "lmstudio") { "lmstudio/local-coder" } else { "bonsai-standalone/local-coder" }

    $providersBlock = [ordered]@{
        lmstudio = [ordered]@{
            settings = [ordered]@{
                baseURL = "http://127.0.0.1:$lmPort/v1"
            }
        }
    }
    if ($coderMode -ne "lmstudio") {
        $providersBlock["bonsai-standalone"] = [ordered]@{
            settings = [ordered]@{
                baseURL = "http://127.0.0.1:$coderPort/v1"
            }
        }
    }

    $ocConfigObj = [ordered]@{
        '$schema'   = "https://opencode.ai/config.json"
        small_model = "lmstudio/local-swarm"
        providers   = $providersBlock
        compaction  = [ordered]@{
            auto   = $true
            keep   = [ordered]@{ tokens = 12000 }
            buffer = "20%"
        }
        agents      = [ordered]@{
            compaction      = [ordered]@{ model = "lmstudio/local-swarm" }
            "swarm-scout"   = [ordered]@{ model = "lmstudio/local-swarm" }
            "test-triage"   = [ordered]@{ model = "lmstudio/local-swarm" }
            "local-coder"   = [ordered]@{ model = $coderProviderRef }
            "diff-reviewer" = [ordered]@{ model = $coderProviderRef }
        }
    }

    $ocConfigPath = Join-Path $ocDir "opencode.jsonc"
    if (Test-Path $ocConfigPath) {
        $bak = "$ocConfigPath.bak.$(Get-Date -Format 'yyyyMMdd-HHmmss')"
        Copy-Item $ocConfigPath $bak -Force
        Write-Info "Backed up existing opencode.jsonc -> $bak"
    }
    Write-Utf8NoBom -Path $ocConfigPath -Content ($ocConfigObj | ConvertTo-Json -Depth 8)
    Write-Ok "Wrote $ocConfigPath (UTF-8 no BOM)"

    foreach ($sub in @("rules", "agents", "templates")) {
        $srcSub = Join-Path $packageRootDir $sub
        $dstSub = Join-Path $bundledDir $sub
        if (Test-Path $srcSub) {
            if (Test-Path $dstSub) { Remove-Item $dstSub -Recurse -Force }
            Copy-Item -Path $srcSub -Destination $dstSub -Recurse -Force
        }
    }

    foreach ($helper in @("start-ai-stack.ps1", "stop-ai-stack.ps1", "check-ai-stack.ps1", "sync-ai-rules.ps1", "apply-repo-policies.ps1", "hybridai-menu.ps1", "publish-to-github.ps1")) {
        $src = Join-Path $scriptSourceDir $helper
        $dst = Join-Path $scriptsInstallDir $helper
        if (Test-Path $src) {
            Copy-Item $src $dst -Force
        }
    }

    Write-Info "Deploying global AI policies & syncing from $RulesRepoUrl..."
    $syncScriptInstalled = Join-Path $scriptsInstallDir "sync-ai-rules.ps1"
    $null = Invoke-NativeSafe -FilePath "powershell.exe" -Arguments @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $syncScriptInstalled, "-RepoUrl", $RulesRepoUrl, "-CoderProviderRef", $coderProviderRef) -StreamOutput

    if (Get-Command opencode -ErrorAction SilentlyContinue) {
        Write-Info "Verifying OpenCode model discovery (opencode models)..."
        $ocRes = Invoke-NativeSafe -FilePath "opencode" -Arguments @("models")
        $ocModelsOut = ($ocRes.Output -join "`n")
        if ($ocModelsOut -match "local-swarm") {
            Write-Ok "OpenCode successfully discovered local-swarm."
        } else {
            Write-Warn "OpenCode did not list local-swarm yet. Output preview:"
            Write-Host $ocModelsOut -ForegroundColor DarkGray
        }
    }

    # =========================================================================
    Write-Banner "STEP 7 / 9 : T3 CODE LOGIN & PROVIDER WIRING ($overseer)"

    $t3Exe = $t3ExeCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1
    if ($t3Exe) {
        Write-Info "Launching T3 Code..."
        Start-Process $t3Exe
    } else {
        Write-Info "Please open T3 Code from the Start Menu."
    }

    Write-Host ""
    if ($overseer -eq "Claude") {
        Write-Host "Complete these steps inside T3 Code (CLAUDE OVERSEER PATH):" -ForegroundColor Yellow
        Write-Host "  1. Settings -> Providers -> Enable & Sign into Anthropic / Claude (or Claude Code)." -ForegroundColor White
        Write-Host "     (If using Claude Code CLI auth, you can also run 'claude' once in a terminal to sign in.)" -ForegroundColor Gray
        Write-Host "  2. Settings -> Providers -> Enable OpenCode -> click 'Refresh provider status'." -ForegroundColor White
        Write-Host "     (Confirm BOTH Claude/Anthropic and OpenCode show healthy/connected.)" -ForegroundColor Gray
        Write-Host "  3. Settings -> Threads -> Text generation model:" -ForegroundColor White
        Write-Host "       - Endpoint : http://127.0.0.1:$lmPort/v1" -ForegroundColor Gray
        Write-Host "       - Model ID : local-swarm  (offloads titles/commits/PRs to 4B = saves Claude quota)" -ForegroundColor Gray
        Pause-ForUser "Press [Enter] once you have signed into Claude and configured T3 Code"
    } else {
        Write-Host "Complete these steps inside T3 Code (GEMINI OVERSEER PATH):" -ForegroundColor Yellow
        Write-Host "  1. Settings -> Providers -> Sign into Google (Google Antigravity / Gemini Pro)." -ForegroundColor White
        Write-Host "  2. Settings -> Providers -> Enable OpenCode -> click 'Refresh provider status'." -ForegroundColor White
        Write-Host "     (Confirm BOTH Google and OpenCode show healthy/connected.)" -ForegroundColor Gray
        Write-Host "  3. Settings -> Threads -> Text generation model:" -ForegroundColor White
        Write-Host "       - Endpoint : http://127.0.0.1:$lmPort/v1" -ForegroundColor Gray
        Write-Host "       - Model ID : local-swarm  (offloads titles/commits/PRs to 4B = saves Gemini quota)" -ForegroundColor Gray
        Pause-ForUser "Press [Enter] once you have signed into Google and configured T3 Code"
    }

    # =========================================================================
    Write-Banner "STEP 8 / 9 : SAVE STATE, SINGLE DESKTOP MENU & OPTIONAL AUTO-SYNC"

    $stateObj = [ordered]@{
        installerVersion = $InstallerVersion
        installedAt      = (Get-Date -Format "o")
        overseer         = $overseer
        rulesRepoUrl     = $RulesRepoUrl
        gpuName          = $primaryGpu.Name
        gpuVendor        = $primaryGpu.Vendor
        gpuVramGB        = $primaryGpu.VramGB
        lmStudioPort     = $lmPort
        swarmModelKey    = $swarmKey
        swarmCtx         = $swarmCtx
        coderMode        = $coderMode
        coderPort        = $coderPort
        coderModelKey    = $coderKey
        coderCtx         = $coderCtx
        ttlSeconds       = $ttlSec
    }
    $statePath = Join-Path $stackHome "stack-state.json"
    Write-Utf8NoBom -Path $statePath -Content ($stateObj | ConvertTo-Json -Depth 5)
    Write-Ok "Saved configuration state to $statePath"

    $menuBat = "@echo off`r`ntitle HybridAI Control Panel`r`npowershell.exe -NoProfile -ExecutionPolicy Bypass -File `"%~dp0scripts\hybridai-menu.ps1`"`r`n"
    $menuBatPath = Join-Path $stackHome "HybridAI-Control-Panel.bat"
    Write-Utf8NoBom -Path $menuBatPath -Content $menuBat
    Write-Ok "Installed HybridAI Control Panel at $menuBatPath"

    $wantShortcut = Read-Host "Create ONE Desktop shortcut ('HybridAI') for the Control Panel menu? (Y/n)"
    if ($wantShortcut -notmatch "^(?i)n") {
        Create-DesktopShortcut -Name "HybridAI" -TargetPath $menuBatPath -Description "HybridAI Control Panel (Start, Stop, Health Check, Sync Rules, Optimize Project)"
    }

    $wantLogonSync = Read-Host "Auto-sync global AI rules from GitHub (TheJarrettHood/Hybrid-AI) whenever you log into Windows? (Y/n)"
    if ($wantLogonSync -notmatch "^(?i)n") {
        try {
            $taskAction = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$syncScriptInstalled`" -Quiet"
            $taskTrigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
            Register-ScheduledTask -TaskName "HybridAI-SyncRules" -Action $taskAction -Trigger $taskTrigger -Description "Silently syncs global HybridAI rules and subagents from https://github.com/TheJarrettHood/Hybrid-AI" -Force | Out-Null
            Write-Ok "Registered Windows Logon auto-sync task: HybridAI-SyncRules"
        } catch {
            Write-Warn "Could not register Windows logon task (rules will still auto-sync every time you click Start AI Stack): $($_.Exception.Message)"
        }
    }

    Write-Host ""
    Write-Info "Global AI rules are ALREADY active across every project on this PC (no per-repo setup required)."
    $wireRepo = Read-Host "Optional: add REPO_MAP.md + t3.json worktree helpers to a specific Git repo now? (y/N)"
    if ($wireRepo -match "^(?i)y") {
        $applyScript = Join-Path $scriptsInstallDir "apply-repo-policies.ps1"
        $null = Invoke-NativeSafe -FilePath "powershell.exe" -Arguments @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $applyScript) -StreamOutput
    }

    # =========================================================================
    Write-Banner "STEP 9 / 9 : VERSION SNAPSHOT & FINAL LIVE DIAGNOSTICS"

    $gitVer    = if (Get-Command git -ErrorAction SilentlyContinue)      { (Invoke-NativeSafe "git" @("--version")).Output | Select-Object -First 1 } else { "N/A" }
    $nodeVer   = if (Get-Command node -ErrorAction SilentlyContinue)     { (Invoke-NativeSafe "node" @("-v")).Output | Select-Object -First 1 } else { "N/A" }
    $lmsVer    = if (Get-Command lms -ErrorAction SilentlyContinue)      { (Invoke-NativeSafe "lms" @("--version")).Output | Select-Object -First 1 } else { "N/A" }
    $ocVer     = if (Get-Command opencode -ErrorAction SilentlyContinue) { (Invoke-NativeSafe "opencode" @("--version")).Output | Select-Object -First 1 } else { "N/A" }
    $claudeVer = if ($overseer -eq "Claude" -and (Get-Command claude -ErrorAction SilentlyContinue)) { (Invoke-NativeSafe "claude" @("--version")).Output | Select-Object -First 1 } else { "N/A" }

    $overseerDetail = if ($overseer -eq "Claude") { "Claude via T3 Code (CLI: $claudeVer)" } else { "Gemini Pro via T3 Code (Google Antigravity)" }

    $versionsMd = @"
# HybridAI Stack - Recorded Versions
Installed with: HybridAI v$InstallerVersion
Captured: $(Get-Date -Format "yyyy-MM-dd HH:mm:ss")

Stabilization Rule: Run for 2-4 weeks to catch any early driver / llama.cpp
issues, update this snapshot once stable, then freeze app updates for ~6 months.

| Component | Recorded Value |
| :--- | :--- |
| OS | $($osInfo.Caption) (Build $($osInfo.BuildNumber)) |
| Primary GPU | $($primaryGpu.Name) ($($primaryGpu.VramGB) GB VRAM, Driver: $($primaryGpu.DriverVersion)) |
| Git | $gitVer |
| Node.js | $nodeVer |
| LM Studio CLI (lms) | $lmsVer |
| OpenCode CLI | $ocVer |
| Tier 1 (local-swarm) | $swarmKey (ctx=$swarmCtx, ttl=${ttlSec}s) |
| Tier 2 (local-coder) | $coderKey (mode=$coderMode, port=$coderPort, ctx=$coderCtx, ttl=${ttlSec}s) |
| Tier 3 (Overseer) | $overseerDetail |
| Global Rules Repo | $RulesRepoUrl |
"@

    $versionsPath = Join-Path $stackHome "STACK_VERSIONS.md"
    Write-Utf8NoBom -Path $versionsPath -Content $versionsMd
    Write-Ok "Recorded baseline versions in $versionsPath"

    Write-Host ""
    Write-Info "Running final full health check + LivePing..."
    $checkScript = Join-Path $scriptsInstallDir "check-ai-stack.ps1"
    $null = Invoke-NativeSafe -FilePath "powershell.exe" -Arguments @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $checkScript, "-LivePing") -StreamOutput

    Write-Banner "HYBRIDAI v$InstallerVersion COMPLETE - READY TO CODE"
    $threadLabel = if ($overseer -eq "Claude") { "Claude" } else { "Gemini" }
    Write-Host "Open ANY project in T3 Code (global rules are already active!), start a $threadLabel thread in PLAN mode, and test:" -ForegroundColor Cyan
    Write-Host "  1. Swarm test : @swarm-scout:opencode map the main entry points in this repo" -ForegroundColor White
    Write-Host "  2. Coder test : @local-coder:opencode make a small scoped edit in a worktree & run 1 test" -ForegroundColor White
    Write-Host "  3. Diff audit : @diff-reviewer:opencode audit the git diff against the brief" -ForegroundColor White
    Write-Host ""
    Write-Host "Desktop Control Panel : HybridAI (launches $menuBatPath)" -ForegroundColor Green
    Write-Host "GitHub Rules Sync URL : $RulesRepoUrl" -ForegroundColor Green
    Write-Host "Full setup log        : $logFile" -ForegroundColor Gray
}
finally {
    if ($transcriptActive) {
        try { Stop-Transcript | Out-Null } catch { }
    }
}
